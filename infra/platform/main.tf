terraform {
  required_version = ">= 1.10.0"
  backend "s3" {}
  required_providers {
    helm = { source = "hashicorp/helm", version = "3.1.1" }
  }
}

variable "env" { type = string }
variable "disabled_sites" {
  type    = set(string)
  default = []
}
variable "contexts" {
  type    = map(string)
  default = {}
}
variable "monitoring_file" { type = string }
variable "kubeconfig" {
  type    = string
  default = "~/.kube/config"
}

provider "helm" {
  alias    = "site"
  for_each = var.contexts
  kubernetes = {
    config_path    = pathexpand(var.kubeconfig)
    config_context = each.value
  }
}

locals {
  active        = { for site, ctx in var.contexts : site => ctx if !contains(var.disabled_sites, site) }
  istio         = "${path.module}/.charts/istio-1.28.3/manifests/charts"
  istio_version = "1.28.3"
  ingress       = { for site, ctx in local.active : site => ctx if contains(["eu", "dr"], site) }
}

resource "helm_release" "base" {
  for_each         = local.active
  provider         = helm.site[each.key]
  name             = "istio-base"
  chart            = "${local.istio}/base"
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
}

resource "helm_release" "istiod" {
  for_each         = local.active
  provider         = helm.site[each.key]
  name             = "istiod"
  chart            = "${local.istio}/istio-control/istio-discovery"
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
  values           = [file("${path.module}/istiod-${var.env}.yaml")]
  depends_on       = [helm_release.base]
}

resource "helm_release" "gateway" {
  for_each         = local.ingress
  provider         = helm.site[each.key]
  name             = "istio-ingressgateway"
  chart            = "${local.istio}/gateway"
  version          = local.istio_version
  namespace        = "istio-ingress"
  create_namespace = true
  values           = [file("${path.module}/gateway-${var.env}.yaml")]
  depends_on       = [helm_release.istiod]
}

resource "helm_release" "monitoring" {
  for_each         = local.active
  provider         = helm.site[each.key]
  name             = "monitoring"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "80.6.0"
  namespace        = "monitoring"
  create_namespace = true
  values           = [file("${path.module}/${var.monitoring_file}")]
  depends_on       = [helm_release.istiod]
}
