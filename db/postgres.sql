-- PostgreSQL 17. Минимальная схема и запросы приложения.
-- Даты хранятся как timestamptz. Задания и окна агрегации считаются в UTC.
-- В промышленном развёртывании часовые партиции создаются заранее.

CREATE TYPE region_code AS ENUM ('eu', 'na', 'asia');
CREATE TYPE probe_outcome AS ENUM ('ok', 'failed', 'unsupported', 'missing');
CREATE TYPE monitor_status AS ENUM ('no_data', 'healthy', 'suspect', 'down', 'unknown', 'paused');
CREATE TYPE notice_status AS ENUM ('pending', 'sending', 'retry', 'accepted', 'failed', 'cancelled');

CREATE TABLE project (
    id uuid PRIMARY KEY,
    owner_id uuid NOT NULL,
    owner_email text NOT NULL,
    access_version bigint NOT NULL DEFAULT 1
);

CREATE TABLE project_observer (
    project_id uuid NOT NULL REFERENCES project(id),
    user_id uuid NOT NULL,
    email text NOT NULL,
    PRIMARY KEY (project_id, user_id)
);

CREATE TABLE monitor (
    id uuid PRIMARY KEY,
    project_id uuid NOT NULL REFERENCES project(id),
    url text NOT NULL CHECK (length(url) <= 2048),
    expected_codes smallint[] NOT NULL CHECK (cardinality(expected_codes) BETWEEN 1 AND 100),
    recipient_ids uuid[] NOT NULL CHECK (cardinality(recipient_ids) <= 5),
    version bigint NOT NULL DEFAULT 1,
    paused boolean NOT NULL DEFAULT false,
    deleted_at timestamptz,
    phase_second smallint NOT NULL CHECK (phase_second BETWEEN 0 AND 59),
    next_due_at timestamptz NOT NULL,
    UNIQUE (project_id, id)
);
CREATE INDEX monitor_due_idx ON monitor (next_due_at, id) WHERE NOT paused AND deleted_at IS NULL;
CREATE INDEX monitor_project_idx ON monitor (project_id, id) WHERE deleted_at IS NULL;

-- История версий даёт независимый знаменатель SLO даже при простое планировщика.
CREATE TABLE monitor_schedule (
    monitor_id uuid NOT NULL REFERENCES monitor(id),
    version bigint NOT NULL,
    valid_from timestamptz NOT NULL,
    valid_to timestamptz,
    first_slot timestamptz,
    PRIMARY KEY (monitor_id, version),
    CHECK (valid_to IS NULL OR valid_to >= valid_from)
);
CREATE INDEX monitor_schedule_time_idx ON monitor_schedule (valid_from, valid_to);

CREATE TABLE probe_node (
    id text PRIMARY KEY,
    region region_code NOT NULL,
    address text NOT NULL,
    priority smallint NOT NULL,
    enabled boolean NOT NULL DEFAULT true,
    healthy boolean NOT NULL DEFAULT false,
    observed_at timestamptz,
    version bigint NOT NULL DEFAULT 1,
    UNIQUE (region, priority)
);

CREATE TABLE incident (
    id uuid PRIMARY KEY,
    monitor_id uuid NOT NULL REFERENCES monitor(id),
    opened_at timestamptz NOT NULL,
    closed_at timestamptz,
    close_reason text CHECK (close_reason IN ('recovered', 'monitor_disabled'))
);
CREATE UNIQUE INDEX one_open_incident ON incident (monitor_id) WHERE closed_at IS NULL;
CREATE INDEX incident_history_idx ON incident (monitor_id, opened_at DESC, id DESC);

CREATE TABLE monitor_state (
    monitor_id uuid PRIMARY KEY REFERENCES monitor(id),
    project_id uuid NOT NULL,
    version bigint NOT NULL,
    status monitor_status NOT NULL DEFAULT 'no_data',
    last_slot timestamptz,
    last_finished_at timestamptz,
    down_streak smallint NOT NULL DEFAULT 0,
    up_streak smallint NOT NULL DEFAULT 0,
    incident_id uuid REFERENCES incident(id),
    regional jsonb NOT NULL DEFAULT '[]'::jsonb,
    FOREIGN KEY (project_id, monitor_id) REFERENCES monitor(project_id, id)
);
CREATE INDEX monitor_state_incident_idx ON monitor_state (incident_id) WHERE incident_id IS NOT NULL;
CREATE INDEX monitor_state_page_idx ON monitor_state (project_id, status, monitor_id);

CREATE TABLE check_round (
    monitor_id uuid NOT NULL REFERENCES monitor(id),
    scheduled_at timestamptz NOT NULL,
    version bigint NOT NULL,
    finished_at timestamptz,
    complete boolean,
    PRIMARY KEY (monitor_id, scheduled_at)
) PARTITION BY RANGE (scheduled_at);
CREATE INDEX check_round_unfinished_idx ON check_round (scheduled_at, monitor_id) WHERE finished_at IS NULL;

CREATE TABLE probe_result (
    monitor_id uuid NOT NULL,
    scheduled_at timestamptz NOT NULL,
    region region_code NOT NULL,
    node_id text REFERENCES probe_node(id),
    outcome probe_outcome NOT NULL,
    began_at timestamptz,
    duration_ms integer CHECK (duration_ms BETWEEN 0 AND 5000),
    http_status smallint CHECK (http_status BETWEEN 100 AND 599),
    reason text,
    PRIMARY KEY (monitor_id, scheduled_at, region),
    FOREIGN KEY (monitor_id, scheduled_at) REFERENCES check_round (monitor_id, scheduled_at)
) PARTITION BY RANGE (scheduled_at);
CREATE INDEX probe_result_hour_scan_idx ON probe_result (scheduled_at, monitor_id, region);

CREATE TABLE hourly_rollup (
    monitor_id uuid NOT NULL REFERENCES monitor(id),
    hour timestamptz NOT NULL,
    region region_code NOT NULL,
    ok_count integer NOT NULL,
    fail_count integer NOT NULL,
    missing_count integer NOT NULL,
    unsupported_count integer NOT NULL,
    timeout_count integer NOT NULL,
    p50_ms integer,
    p95_ms integer,
    p99_ms integer,
    PRIMARY KEY (monitor_id, hour, region)
) PARTITION BY RANGE (hour);

-- DEFAULT оставляет схему запускаемой для локального стенда. В production этот
-- набор остаётся пустым, а возрастные партиции удаляются командой DROP TABLE.
CREATE TABLE check_round_default PARTITION OF check_round DEFAULT;
CREATE TABLE probe_result_default PARTITION OF probe_result DEFAULT;
CREATE TABLE hourly_rollup_default PARTITION OF hourly_rollup DEFAULT;

CREATE TABLE notification (
    id uuid PRIMARY KEY,
    monitor_id uuid NOT NULL REFERENCES monitor(id),
    incident_id uuid NOT NULL REFERENCES incident(id),
    recipient_id uuid NOT NULL,
    event_kind text NOT NULL CHECK (event_kind IN ('opened', 'recovered')),
    created_at timestamptz NOT NULL,
    body jsonb NOT NULL,
    status notice_status NOT NULL DEFAULT 'pending',
    attempts smallint NOT NULL DEFAULT 0,
    attempt_token uuid,
    due_at timestamptz NOT NULL,
    lease_until timestamptz,
    accepted_at timestamptz,
    provider_id text,
    last_error text,
    UNIQUE (incident_id, event_kind, recipient_id)
);
CREATE INDEX notification_due_idx ON notification (due_at, id) WHERE status IN ('pending', 'retry');
CREATE INDEX notification_lease_idx ON notification (lease_until, id) WHERE status = 'sending';
CREATE INDEX notification_expiry_idx ON notification (created_at) WHERE status IN ('pending', 'retry', 'sending');
CREATE INDEX notification_history_idx ON notification (monitor_id, created_at DESC, id DESC);

CREATE TABLE api_idempotency (
    actor_id uuid NOT NULL,
    operation text NOT NULL,
    request_key uuid NOT NULL,
    request_hash text NOT NULL,
    request_scope uuid,
    written_at timestamptz NOT NULL,
    response_code integer,
    response jsonb,
    PRIMARY KEY (actor_id, operation, request_key)
);
CREATE INDEX api_idempotency_expiry_idx ON api_idempotency (written_at);

CREATE FUNCTION can_view_project(p_project uuid, p_actor uuid) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM project WHERE id = p_project AND owner_id = p_actor)
        OR EXISTS (SELECT 1 FROM project_observer WHERE project_id = p_project AND user_id = p_actor);
$$;

CREATE FUNCTION first_slot(p_now timestamptz, p_phase smallint) RETURNS timestamptz
LANGUAGE sql STABLE AS $$
    SELECT date_trunc('minute', p_now) + make_interval(secs => p_phase)
        + CASE WHEN date_trunc('minute', p_now) + make_interval(secs => p_phase) <= p_now
               THEN interval '1 minute' ELSE interval '0' END;
$$;

-- adminVerified передаёт сервер после проверки JWT. Хеш включает тело, путь,
-- If-Match и метод. Возвращаемый JSON содержит HTTP-код и данные ответа.
-- query: writeConfig (S1). Один вызов и COMMIT являются одной транзакцией.
CREATE FUNCTION write_config(
    op text, actor uuid, admin_verified boolean, idem uuid, payload_hash text,
    project_key uuid, monitor_key uuid, node_key text, expected_version bigint, input jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    at_time timestamptz := clock_timestamp();
    memo api_idempotency%ROWTYPE;
    p project%ROWTYPE;
    m monitor%ROWTYPE;
    node probe_node%ROWTYPE;
    observers jsonb;
    targets uuid[];
    codes smallint[];
    response_data jsonb;
    http_code integer := 200;
BEGIN
    IF op = 'setProbeNodeEnabled' THEN
        IF NOT admin_verified THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = 'P0403'; END IF;
    ELSE
        SELECT * INTO p FROM project WHERE id = project_key FOR UPDATE;
        IF NOT FOUND OR p.owner_id <> actor THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = 'P0403'; END IF;
    END IF;

    INSERT INTO api_idempotency (actor_id, operation, request_key, request_hash, request_scope, written_at)
    VALUES (actor, op, idem, payload_hash, project_key, at_time)
    ON CONFLICT DO NOTHING;
    SELECT * INTO memo FROM api_idempotency
    WHERE actor_id = actor AND operation = op AND request_key = idem FOR UPDATE;
    IF memo.request_hash <> payload_hash OR memo.request_scope IS DISTINCT FROM project_key THEN
        RAISE EXCEPTION 'idempotency key conflict' USING ERRCODE = 'P0409';
    END IF;
    IF memo.response_code IS NOT NULL THEN
        RETURN jsonb_build_object('code', memo.response_code, 'body', memo.response);
    END IF;

    IF op = 'replaceProjectAccess' THEN
        IF p.access_version <> expected_version THEN RAISE EXCEPTION 'version conflict' USING ERRCODE = 'P0409'; END IF;
        observers := input->'observers';
        IF EXISTS (SELECT 1 FROM jsonb_to_recordset(observers) AS o("userId" uuid, email text) WHERE o."userId" = p.owner_id)
           OR (SELECT count(*) FROM jsonb_to_recordset(observers) AS o("userId" uuid, email text))
              <> (SELECT count(DISTINCT o."userId") FROM jsonb_to_recordset(observers) AS o("userId" uuid, email text)) THEN
            RAISE EXCEPTION 'invalid observers' USING ERRCODE = 'P0422';
        END IF;
        DELETE FROM project_observer WHERE project_id = project_key;
        INSERT INTO project_observer SELECT project_key, o."userId", o.email
        FROM jsonb_to_recordset(observers) AS o("userId" uuid, email text);
        UPDATE project SET access_version = access_version + 1 WHERE id = project_key RETURNING * INTO p;
        response_data := jsonb_build_object('projectId', p.id, 'version', p.access_version, 'observers', observers);
    ELSIF op = 'setProbeNodeEnabled' THEN
        SELECT * INTO node FROM probe_node WHERE id = node_key FOR UPDATE;
        IF NOT FOUND THEN RAISE EXCEPTION 'node not found' USING ERRCODE = 'P0404'; END IF;
        IF node.version <> expected_version THEN RAISE EXCEPTION 'version conflict' USING ERRCODE = 'P0409'; END IF;
        UPDATE probe_node SET enabled = (input->>'enabled')::boolean, version = version + 1
        WHERE id = node_key RETURNING * INTO node;
        response_data := jsonb_build_object('nodeId', node.id, 'region', node.region, 'enabled', node.enabled,
            'healthy', node.healthy, 'observedAt', node.observed_at, 'version', node.version);
    ELSE
        IF op IN ('createMonitor', 'replaceMonitor') THEN
            targets := ARRAY(SELECT jsonb_array_elements_text(input->'recipientIds')::uuid);
            codes := ARRAY(SELECT jsonb_array_elements_text(input->'expectedCodes')::smallint);
            IF cardinality(codes) = 0 THEN codes := ARRAY(SELECT generate_series(200, 299)::smallint); END IF;
            IF EXISTS (SELECT 1 FROM unnest(targets) AS u(id) WHERE NOT can_view_project(project_key, u.id)) THEN
                RAISE EXCEPTION 'unknown recipient' USING ERRCODE = 'P0422';
            END IF;
        END IF;
        IF op = 'createMonitor' THEN
            INSERT INTO monitor (id, project_id, url, expected_codes, recipient_ids, phase_second, next_due_at)
            SELECT monitor_key, project_key, input->>'url', codes, targets, phase, first_slot(at_time, phase)
            FROM (SELECT (get_byte(uuid_send(monitor_key), 15) % 60)::smallint AS phase) s
            RETURNING * INTO m;
            http_code := 201;
        ELSE
            SELECT * INTO m FROM monitor WHERE id = monitor_key AND project_id = project_key AND deleted_at IS NULL FOR UPDATE;
            IF NOT FOUND THEN RAISE EXCEPTION 'monitor not found' USING ERRCODE = 'P0404'; END IF;
            IF m.version <> expected_version THEN RAISE EXCEPTION 'version conflict' USING ERRCODE = 'P0409'; END IF;
            IF op NOT IN ('replaceMonitor','setMonitorPaused','deleteMonitor') THEN
                RAISE EXCEPTION 'unknown operation' USING ERRCODE = 'P0400';
            END IF;
            at_time := clock_timestamp();
            UPDATE monitor_schedule SET valid_to = at_time WHERE monitor_id = m.id AND version = m.version;
            UPDATE monitor SET
                url = CASE WHEN op = 'replaceMonitor' THEN input->>'url' ELSE url END,
                expected_codes = coalesce(codes, expected_codes),
                recipient_ids = coalesce(targets, recipient_ids),
                paused = CASE WHEN op = 'setMonitorPaused' THEN (input->>'paused')::boolean ELSE paused END,
                deleted_at = CASE WHEN op = 'deleteMonitor' THEN at_time ELSE deleted_at END,
                version = version + 1,
                next_due_at = first_slot(at_time, phase_second)
            WHERE id = monitor_key RETURNING * INTO m;
        END IF;
        INSERT INTO monitor_schedule (monitor_id, version, valid_from, first_slot)
        VALUES (m.id, m.version, at_time, CASE WHEN NOT m.paused AND m.deleted_at IS NULL THEN m.next_due_at END);
        IF m.paused OR m.deleted_at IS NOT NULL THEN
            UPDATE incident SET closed_at = at_time, close_reason = 'monitor_disabled'
            WHERE monitor_id = m.id AND closed_at IS NULL;
            UPDATE notification SET status = 'cancelled' WHERE monitor_id = m.id AND status IN ('pending','retry');
        END IF;
        INSERT INTO monitor_state (monitor_id, project_id, version, status)
        VALUES (m.id, m.project_id, m.version, CASE WHEN m.paused THEN 'paused'::monitor_status ELSE 'no_data'::monitor_status END)
        ON CONFLICT (monitor_id) DO UPDATE SET version = m.version, status = EXCLUDED.status,
            down_streak = 0, up_streak = 0, last_slot = NULL, last_finished_at = NULL, regional = '[]',
            incident_id = CASE WHEN m.paused OR m.deleted_at IS NOT NULL THEN NULL ELSE monitor_state.incident_id END;
        IF op = 'deleteMonitor' THEN
            http_code := 204;
        ELSE
            response_data := jsonb_build_object('id', m.id, 'projectId', m.project_id, 'version', m.version, 'paused', m.paused,
                'settings', jsonb_build_object('url', m.url, 'expectedCodes', m.expected_codes, 'recipientIds', m.recipient_ids));
        END IF;
    END IF;
    UPDATE api_idempotency SET response_code = http_code, response = response_data
    WHERE actor_id = actor AND operation = op AND request_key = idem;
    RETURN jsonb_build_object('code', http_code, 'body', response_data);
END;
$$;

-- query: readStates (S3). Курсор подписан по (actor, project, filter, last_id).
-- Возвращаются limit+1 записей. Список прав и настройки получает только владелец.
PREPARE readStates(uuid, uuid, monitor_status, uuid, integer) AS
SELECT p.id,
       CASE WHEN p.owner_id = $2 THEN jsonb_build_object('projectId', p.id, 'version', p.access_version,
           'observers', (SELECT coalesce(jsonb_agg(jsonb_build_object('userId', o.user_id, 'email', o.email)
           ORDER BY o.user_id), '[]'::jsonb) FROM project_observer o WHERE o.project_id = p.id)) END AS owner_access,
       (SELECT coalesce(jsonb_agg(to_jsonb(items) ORDER BY items.id), '[]'::jsonb)
        FROM (SELECT m.id, m.url, s.version, s.status, s.last_finished_at, s.incident_id, s.regional,
              CASE WHEN p.owner_id = $2 THEN jsonb_strip_nulls(jsonb_build_object('url', m.url,
                   'expectedCodes', CASE WHEN m.expected_codes = ARRAY(SELECT generate_series(200, 299)::smallint)
                                         THEN NULL ELSE to_jsonb(m.expected_codes) END,
                   'recipientIds', m.recipient_ids)) END AS owner_settings,
              coalesce(s.last_finished_at < statement_timestamp() - interval '90 seconds', false) AS stale
              FROM monitor m JOIN monitor_state s ON s.monitor_id = m.id
              WHERE m.project_id = p.id AND m.deleted_at IS NULL
                AND ($3 IS NULL OR s.status = $3) AND ($4 IS NULL OR m.id > $4)
              ORDER BY m.id LIMIT ($5 + 1)) items) AS monitors
FROM project p WHERE p.id = $1 AND can_view_project($1, $2);

-- query: readProbeNodes (S3). После проверки административной роли в API.
PREPARE readProbeNodes AS
SELECT id, region, enabled, healthy AND observed_at >= statement_timestamp() - interval '15 seconds' AS healthy,
       observed_at, version
FROM probe_node ORDER BY region, priority;

-- query: readHistory (S4). Один запрос, один снимок прав и данных.
-- Пары created_at/id ограничивают две независимые страницы событий в общем курсоре.
PREPARE readHistory(uuid, uuid, uuid, timestamptz, timestamptz, text, timestamptz, uuid, timestamptz, uuid) AS
SELECT m.id,
       CASE WHEN $6 = 'raw' THEN (SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r.scheduled_at, r.region), '[]'::jsonb)
           FROM (SELECT scheduled_at, region, outcome, duration_ms, http_status, reason FROM probe_result
                 WHERE monitor_id = $3 AND scheduled_at >= $4 AND scheduled_at < $5 ORDER BY scheduled_at, region LIMIT 4320) r) END AS raw,
       CASE WHEN $6 = 'hour' THEN (SELECT coalesce(jsonb_agg(to_jsonb(h) ORDER BY h.hour, h.region), '[]'::jsonb)
           FROM (SELECT hour, region, ok_count, fail_count, missing_count, unsupported_count, timeout_count, p50_ms, p95_ms, p99_ms
                 FROM hourly_rollup WHERE monitor_id = $3 AND hour >= $4 AND hour < $5 ORDER BY hour, region LIMIT 6480) h) END AS hourly,
       (SELECT coalesce(jsonb_agg(to_jsonb(i) ORDER BY i.opened_at DESC, i.id DESC), '[]'::jsonb)
        FROM (SELECT id, opened_at, closed_at, close_reason FROM incident WHERE monitor_id = $3 AND opened_at < $5
              AND (closed_at IS NULL OR closed_at >= $4) AND ($7 IS NULL OR (opened_at,id) < ($7,$8))
              ORDER BY opened_at DESC, id DESC LIMIT 101) i) AS incidents,
       (SELECT coalesce(jsonb_agg(to_jsonb(n) ORDER BY n.created_at DESC, n.id DESC), '[]'::jsonb)
        FROM (SELECT id, incident_id, recipient_id, event_kind, status, created_at, accepted_at FROM notification
              WHERE monitor_id = $3 AND created_at >= $4 AND created_at < $5 AND ($9 IS NULL OR (created_at,id) < ($9,$10))
              ORDER BY created_at DESC, id DESC LIMIT 101) n) AS notices
FROM monitor m WHERE m.id = $3 AND m.project_id = $1 AND can_view_project($1, $2);

-- query: claimDue (S2). Фиксация слота и продвижение расписания атомарны.
-- Повторы доставки этого SQL-вызова отключены. Записанные незавершённые слоты
-- находит listExpiredRounds. Берём до 200 раундов за цикл.
PREPARE claimDue(timestamptz) AS
WITH due AS (
    SELECT id, next_due_at, version, url, expected_codes FROM monitor
    WHERE NOT paused AND deleted_at IS NULL AND next_due_at <= $1
    ORDER BY next_due_at, id FOR UPDATE SKIP LOCKED LIMIT 200
), advanced AS (
    UPDATE monitor AS m SET next_due_at = d.next_due_at + interval '1 minute'
    FROM due d WHERE m.id = d.id RETURNING m.id
), claimed AS (
    INSERT INTO check_round (monitor_id, scheduled_at, version)
    SELECT d.id, d.next_due_at, d.version FROM due d JOIN advanced a ON a.id = d.id
    ON CONFLICT DO NOTHING RETURNING monitor_id, scheduled_at, version
), routes AS (
    SELECT DISTINCT ON (region) id, region, address FROM probe_node
    WHERE enabled AND healthy AND observed_at > $1 - interval '15 seconds' ORDER BY region, priority
)
SELECT c.*, d.url, d.expected_codes, (SELECT coalesce(jsonb_agg(to_jsonb(routes)), '[]'::jsonb) FROM routes) AS routes
FROM claimed c JOIN due d ON c.monitor_id = d.id;

-- query: listExpiredRounds (S2). Кто первый завершит строку, определяется её блокировкой.
PREPARE listExpiredRounds(timestamptz) AS
SELECT monitor_id, scheduled_at FROM check_round
WHERE finished_at IS NULL AND scheduled_at <= $1 - interval '12 seconds'
ORDER BY scheduled_at LIMIT 4000;

-- query: recordProbeHealth (S2, S3). Запаздывающее измерение не перетирает более свежее.
PREPARE recordProbeHealth(text, timestamptz, boolean) AS
UPDATE probe_node SET healthy = $3, observed_at = $2
WHERE id = $1 AND (observed_at IS NULL OR observed_at < $2);

-- query: finalizeRound (S2, S5). Региональные результаты, состояние, инцидент и outbox
-- фиксируются одной транзакцией. Отсутствующий регион становится missing.
-- p_results содержит один нормализованный результат для каждого ответившего региона.
CREATE FUNCTION finalize_round(p_monitor uuid, slot timestamptz, p_results jsonb, sender text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    m monitor%ROWTYPE;
    r check_round%ROWTYPE;
    s monitor_state%ROWTYPE;
    observed jsonb;
    n_ok integer;
    n_failed integer;
    has_full boolean;
    transition_kind text;
    now_utc timestamptz := clock_timestamp();
    consecutive boolean;
BEGIN
    -- Общий порядок блокировок для доступа, записи конфигурации и инцидентов.
    PERFORM 1 FROM project WHERE id = (SELECT project_id FROM monitor WHERE id = p_monitor) FOR SHARE;
    SELECT * INTO m FROM monitor WHERE id = p_monitor FOR UPDATE;
    SELECT * INTO r FROM check_round WHERE monitor_id = p_monitor AND scheduled_at = slot FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'round not found' USING ERRCODE = 'P0404'; END IF;
    IF r.finished_at IS NOT NULL THEN
        RETURN jsonb_build_object('complete', r.complete, 'duplicate', true);
    END IF;

    INSERT INTO probe_result (monitor_id, scheduled_at, region, node_id, outcome, began_at, duration_ms, http_status, reason)
    SELECT p_monitor, slot, g.region, active.id,
           CASE WHEN active.id IS NULL THEN 'missing'::probe_outcome ELSE x.outcome END,
           CASE WHEN active.id IS NOT NULL THEN x.began_at END,
           CASE WHEN active.id IS NOT NULL THEN x.duration_ms END,
           CASE WHEN active.id IS NOT NULL THEN x.http_status END,
           CASE WHEN active.id IS NULL THEN 'missing' ELSE x.reason END
    FROM unnest(enum_range(NULL::region_code)) AS g(region)
    LEFT JOIN jsonb_to_recordset(p_results) AS x(region region_code, node_id text, outcome probe_outcome,
        began_at timestamptz, duration_ms integer, http_status smallint, reason text) ON x.region = g.region
    LEFT JOIN probe_node active ON active.id = x.node_id AND active.enabled AND active.healthy AND active.region = g.region
    AND active.observed_at >= slot - interval '15 seconds';

    SELECT count(*) FILTER (WHERE outcome = 'ok'), count(*) FILTER (WHERE outcome = 'failed'),
           bool_and(outcome <> 'missing'), jsonb_agg(jsonb_build_object('region', region, 'outcome', outcome,
               'httpStatus', http_status, 'reason', reason, 'durationMs', duration_ms) ORDER BY region)
    INTO n_ok, n_failed, has_full, observed
    FROM probe_result WHERE monitor_id = p_monitor AND scheduled_at = slot;

    IF m.version = r.version AND NOT m.paused AND m.deleted_at IS NULL THEN
        SELECT * INTO s FROM monitor_state WHERE monitor_id = p_monitor FOR UPDATE;
        IF s.last_slot IS NULL OR s.last_slot < slot THEN
            consecutive := coalesce(s.last_slot = slot - interval '1 minute', false);
            s.down_streak := CASE WHEN n_failed >= 2 THEN CASE WHEN consecutive THEN least(s.down_streak + 1, 2) ELSE 1 END ELSE 0 END;
            s.up_streak := CASE WHEN n_ok >= 2 THEN CASE WHEN consecutive THEN least(s.up_streak + 1, 2) ELSE 1 END ELSE 0 END;
            IF s.down_streak = 2 AND s.incident_id IS NULL THEN
                s.incident_id := md5(p_monitor::text || ':' || extract(epoch FROM slot)::text)::uuid;
                INSERT INTO incident (id, monitor_id, opened_at) VALUES (s.incident_id, p_monitor, now_utc);
                transition_kind := 'opened';
            ELSIF s.up_streak = 2 AND s.incident_id IS NOT NULL THEN
                UPDATE incident SET closed_at = now_utc, close_reason = 'recovered' WHERE id = s.incident_id;
                transition_kind := 'recovered';
            END IF;

            IF transition_kind IS NOT NULL THEN
                INSERT INTO notification (id, monitor_id, incident_id, recipient_id, event_kind, created_at, body, due_at)
                SELECT md5(s.incident_id::text || ':' || transition_kind || ':' || rcp.user_id::text)::uuid,
                       p_monitor, s.incident_id, rcp.user_id, transition_kind, now_utc,
                       jsonb_build_object('from', sender, 'to', rcp.email,
                           'subject', CASE WHEN transition_kind = 'opened' THEN 'Сайт недоступен' ELSE 'Сайт снова доступен' END,
                           'text', 'Монитор ' || m.url || E'\nВремя UTC: ' || (now_utc AT TIME ZONE 'UTC')::text
                               || E'\nРезультаты по регионам: ' || observed::text), now_utc
                FROM (SELECT owner_id AS user_id, owner_email AS email FROM project WHERE id = m.project_id
                      UNION ALL SELECT user_id, email FROM project_observer WHERE project_id = m.project_id) rcp
                WHERE rcp.user_id = ANY(m.recipient_ids)
                ON CONFLICT (incident_id, event_kind, recipient_id) DO NOTHING;
                IF transition_kind = 'recovered' THEN s.incident_id := NULL; END IF;
            END IF;

            UPDATE monitor_state SET last_slot = slot, last_finished_at = now_utc, regional = observed,
                down_streak = s.down_streak, up_streak = s.up_streak, incident_id = s.incident_id,
                status = CASE WHEN n_ok < 2 AND n_failed < 2 THEN 'unknown'::monitor_status
                              WHEN s.incident_id IS NOT NULL THEN 'down'::monitor_status
                              WHEN n_failed >= 2 THEN 'suspect'::monitor_status ELSE 'healthy'::monitor_status END
            WHERE monitor_id = p_monitor;
        END IF;
    END IF;
    UPDATE check_round SET finished_at = clock_timestamp(), complete = has_full
    WHERE monitor_id = p_monitor AND scheduled_at = slot;
    RETURN jsonb_build_object('complete', has_full, 'duplicate', false, 'transition', transition_kind);
END;
$$;

-- query: rollupHour (S4). 100 диапазонов UUID обрабатываются после окончания часа.
-- Интервал [low, high). NULL в high означает последний диапазон.
-- percentiles дискретные по успешным измерениям. Повтор заменяет итоги часа.
PREPARE rollupHour(timestamptz, uuid, uuid) AS
INSERT INTO hourly_rollup (monitor_id, hour, region, ok_count, fail_count, missing_count,
                           unsupported_count, timeout_count, p50_ms, p95_ms, p99_ms)
SELECT monitor_id, $1, region, count(*) FILTER (WHERE outcome = 'ok'),
       count(*) FILTER (WHERE outcome = 'failed'), count(*) FILTER (WHERE outcome = 'missing'),
       count(*) FILTER (WHERE outcome = 'unsupported'), count(*) FILTER (WHERE reason = 'timeout'),
       percentile_disc(0.50) WITHIN GROUP (ORDER BY duration_ms) FILTER (WHERE outcome = 'ok'),
       percentile_disc(0.95) WITHIN GROUP (ORDER BY duration_ms) FILTER (WHERE outcome = 'ok'),
       percentile_disc(0.99) WITHIN GROUP (ORDER BY duration_ms) FILTER (WHERE outcome = 'ok')
FROM probe_result WHERE scheduled_at >= $1 AND scheduled_at < $1 + interval '1 hour'
  AND monitor_id >= $2 AND ($3 IS NULL OR monitor_id < $3)
GROUP BY monitor_id, region
ON CONFLICT (monitor_id, hour, region) DO UPDATE SET ok_count = EXCLUDED.ok_count,
    fail_count = EXCLUDED.fail_count, missing_count = EXCLUDED.missing_count,
    unsupported_count = EXCLUDED.unsupported_count, timeout_count = EXCLUDED.timeout_count,
    p50_ms = EXCLUDED.p50_ms, p95_ms = EXCLUDED.p95_ms, p99_ms = EXCLUDED.p99_ms;

-- query: maintainRetention (фоновый, S2/S4/S5). Удаление строк метаданных выполняется
-- батчами в выделенном процессе планировщика. Сырые и часовые партиции удаляются
-- за границей хранения: сначала дочерняя probe_result, затем check_round.
-- query: rotatePartitions (S2/S4). По именам, рассчитанным из UTC-границ.
-- CREATE TABLE check_round_2026_12_03_00 PARTITION OF check_round
--     FOR VALUES FROM ('2026-12-03 00:00+00') TO ('2026-12-03 01:00+00');
-- CREATE TABLE probe_result_2026_12_03_00 PARTITION OF probe_result
--     FOR VALUES FROM ('2026-12-03 00:00+00') TO ('2026-12-03 01:00+00');
-- CREATE TABLE hourly_rollup_2026_12_03 PARTITION OF hourly_rollup
--     FOR VALUES FROM ('2026-12-03 00:00+00') TO ('2026-12-04 00:00+00');
-- Пример для истёкшего часа: DROP TABLE IF EXISTS probe_result_2026_12_01_00;
-- Затем DROP TABLE IF EXISTS check_round_2026_12_01_00;
-- Для истёкших агрегатов: DROP TABLE IF EXISTS hourly_rollup_2026_09_01.
PREPARE maintainRetention(timestamptz) AS
WITH old_notices AS (
    DELETE FROM notification WHERE created_at < $1 - interval '90 days' RETURNING incident_id
), old_memos AS (
    DELETE FROM api_idempotency WHERE written_at < $1 - interval '24 hours' RETURNING request_key
), old_schedule AS (
    DELETE FROM monitor_schedule WHERE valid_to < $1 - interval '90 days' RETURNING monitor_id
)
SELECT (SELECT count(*) FROM old_notices), (SELECT count(*) FROM old_memos), (SELECT count(*) FROM old_schedule);
-- query: expireIncidents (S4). Старый закрытый инцидент можно убрать после истории писем.
PREPARE expireIncidents(timestamptz) AS
DELETE FROM incident i WHERE i.closed_at < $1 - interval '90 days'
AND NOT EXISTS (SELECT 1 FROM notification WHERE incident_id = i.id)
AND NOT EXISTS (SELECT 1 FROM monitor_state WHERE incident_id = i.id);

-- query: claimNotifications (S5). Одна транзакция забирает до 64 сообщений.
-- Повтор SQL-захвата отключён, истёкшая аренда видна следующему циклу.
PREPARE claimNotifications(timestamptz) AS
WITH candidates AS (
    SELECT n.id FROM notification n JOIN monitor m ON m.id = n.monitor_id
    WHERE (n.status IN ('pending','retry') AND n.due_at <= $1
           OR n.status = 'sending' AND n.lease_until <= $1)
      AND n.created_at > $1 - interval '24 hours' AND n.attempts < 5
      AND NOT m.paused AND m.deleted_at IS NULL
    ORDER BY n.due_at, n.id FOR UPDATE OF n SKIP LOCKED LIMIT 64
)
UPDATE notification n SET status = 'sending', attempts = attempts + 1, attempt_token = gen_random_uuid(),
                          lease_until = $1 + interval '30 seconds'
FROM candidates c WHERE n.id = c.id
RETURNING n.id, n.body, n.created_at, n.attempts, n.attempt_token, n.lease_until;

-- query: saveNotificationAttempt (S5). Токен защищает от ответа старой попытки.
-- При retry due_at = time + backoff, при exhausted или сроке 24 ч ставится failed.
PREPARE saveNotificationAttempt(uuid, uuid, notice_status, timestamptz, timestamptz, text, text) AS
UPDATE notification SET status = $3, accepted_at = $4, due_at = coalesce($5, due_at), provider_id = $6,
                        last_error = $7, lease_until = NULL
WHERE id = $1 AND attempt_token = $2 AND status = 'sending';

-- query: expireNotifications (S5). Раз в минуту переводит просроченные/отменённые записи в конечное состояние.
PREPARE expireNotifications(timestamptz) AS
UPDATE notification n SET status = CASE WHEN m.paused OR m.deleted_at IS NOT NULL
                                        THEN 'cancelled'::notice_status ELSE 'failed'::notice_status END,
                          lease_until = NULL, last_error = 'dispatch_expired'
FROM monitor m WHERE m.id = n.monitor_id
AND (n.status IN ('pending','retry') OR n.status = 'sending' AND n.lease_until <= $1)
AND (n.created_at <= $1 - interval '24 hours' OR n.attempts >= 5 OR m.paused OR m.deleted_at IS NOT NULL);
