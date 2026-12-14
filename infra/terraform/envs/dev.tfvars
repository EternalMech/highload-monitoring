env                = "dev"
kubernetes_version = "1.34"
sites = {
  eu = { region = "eu-central-1", cidr = "10.20.0.0/16", zones = 2, workers_per_zone = 1, worker_zones = 1, instance = "m6i.xlarge", disk_gib = 40 }
}
db_class     = "db.t4g.medium"
db_instances = 1
backup_days  = 1
