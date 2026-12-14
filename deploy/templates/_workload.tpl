{{- define "monitor.workload" -}}
{{- $name := .Chart.Name }}
{{- $v := .Values }}
{{- $g := $v.global }}
{{- $agent := eq $name "probe-agent" }}
{{- $edge := eq $name "gateway" }}
{{- $hpa := dig "enabled" false ($v.hpa | default dict) }}
{{- $labels := dict "app.kubernetes.io/name" $name "app.kubernetes.io/instance" .Release.Name }}
apiVersion: apps/v1
kind: {{ if $agent }}StatefulSet{{ else }}Deployment{{ end }}
metadata:
  name: {{ $name }}
spec:
  {{- if $agent }}
  serviceName: probe-agent
  podManagementPolicy: Parallel
  {{- else }}
  strategy:
    rollingUpdate: {maxUnavailable: 0, maxSurge: 1}
  {{- end }}
  {{- if not $hpa }}
  replicas: {{ $v.replicas }}
  {{- end }}
  selector:
    matchLabels: {{ $labels | toJson }}
  template:
    metadata:
      labels:
        {{- $labels | toYaml | nindent 8 }}
        monitoring.example.com/scrape: "true"
        sidecar.istio.io/inject: "true"
      annotations:
        prometheus.istio.io/merge-metrics: "false"
        sidecar.istio.io/nativeSidecar: "true"
        proxy.istio.io/config: '{"holdApplicationUntilProxyStarts":true,"terminationDrainDuration":"5s"}'
        {{- if $edge }}
        checksum/config: {{ include "monitor.nginx" . | sha256sum }}
        {{- end }}
    spec:
      {{- if $agent }}
      serviceAccountName: probe-agent
      {{- end }}
      terminationGracePeriodSeconds: 60
      {{- if $g.spread }}
      topologySpreadConstraints:
        - topologyKey: topology.kubernetes.io/zone
          maxSkew: 1
          whenUnsatisfiable: DoNotSchedule
          nodeTaintsPolicy: Honor
          labelSelector:
            matchLabels: {{ $labels | toJson }}
      {{- end }}
      containers:
        - name: {{ $name }}
          image: {{ $v.image | quote }}
          ports:
            - {name: http, containerPort: {{ $v.port }}}
            {{- if not $edge }}
            - {name: metrics, containerPort: 9090}
            {{- end }}
            {{- if $agent }}
            - {name: health, containerPort: 8080}
            {{- end }}
          env:
            {{- if not $edge }}
            - {name: METRICS_ADDR, value: ":9090"}
            {{- end }}
            - name: SITE
              value: {{ $g.site | quote }}
            {{- if $agent }}
            - {name: PROBE_ADDR, value: ":8081"}
            - name: REGION
              value: {{ index $g.probeRegions $g.site | quote }}
            - name: NODE_ID
              valueFrom:
                fieldRef: {fieldPath: metadata.name}
            {{- else if not $edge }}
            - name: DATABASE_URL
              valueFrom:
                secretKeyRef: {name: {{ $name }}-db, key: url}
            {{- if eq $name "mailer" }}
            - name: EMAIL_TOKEN
              valueFrom:
                secretKeyRef: {name: mail-provider, key: token}
            {{- end }}
            {{- end }}
          readinessProbe:
            httpGet: {path: /readyz, port: 8080}
            periodSeconds: 2
            failureThreshold: 2
          livenessProbe:
            httpGet: {path: /livez, port: 8080}
            periodSeconds: 10
            failureThreshold: 3
          lifecycle:
            preStop:
              sleep: {seconds: 5}
          resources:
            {{- toYaml $v.resources | nindent 12 }}
          {{- if $edge }}
          volumeMounts:
            - {name: config, mountPath: /etc/nginx/conf.d, readOnly: true}
        - name: nginx-exporter
          image: nginx/nginx-prometheus-exporter:1.4.2
          args: ["--nginx.scrape-uri=http://127.0.0.1:8082/status", "--web.listen-address=:9090"]
          ports:
            - {name: metrics, containerPort: 9090}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {cpu: 100m, memory: 64Mi}
      volumes:
        - name: config
          configMap: {name: gateway}
      {{- end }}
{{- if or $edge $agent (eq $name "monitor-api") }}
---
apiVersion: v1
kind: Service
metadata:
  name: {{ $name }}
spec:
  {{- if $agent }}
  clusterIP: None
  {{- end }}
  selector: {{ $labels | toJson }}
  ports:
    - {name: http, port: {{ $v.port }}, targetPort: {{ $v.port }}}
{{- end }}
{{- if $hpa }}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: {{ $name }}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: {{ $name }}}
  minReplicas: {{ $v.hpa.min }}
  maxReplicas: {{ $v.hpa.max }}
  metrics:
    - type: ContainerResource
      containerResource:
        name: cpu
        container: {{ $name }}
        target: {type: Utilization, averageUtilization: {{ $v.hpa.cpu }}}
{{- end }}
{{- if $g.pdb }}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ $name }}
spec:
  maxUnavailable: 1
  selector:
    matchLabels: {{ $labels | toJson }}
{{- end }}
{{- end }}
