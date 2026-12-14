env                = "prod"
kubernetes_version = "1.34"
sites = {
  eu   = { region = "eu-central-1", cidr = "10.10.0.0/16", zones = 3, workers_per_zone = 2, worker_zones = 3, instance = "m6i.2xlarge", disk_gib = 80 }
  dr   = { region = "eu-west-1", cidr = "10.11.0.0/16", zones = 3, workers_per_zone = 2, worker_zones = 3, instance = "m6i.2xlarge", disk_gib = 80 }
  us   = { region = "us-east-1", cidr = "10.12.0.0/16", zones = 3, workers_per_zone = 1, worker_zones = 3, instance = "m6i.2xlarge", disk_gib = 80 }
  asia = { region = "ap-southeast-1", cidr = "10.13.0.0/16", zones = 3, workers_per_zone = 1, worker_zones = 3, instance = "m6i.2xlarge", disk_gib = 80 }
}
db_class     = "db.r6g.8xlarge"
db_instances = 3
backup_days  = 30
