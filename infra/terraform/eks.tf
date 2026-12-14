locals {
  subnets = { for site, s in var.sites : site => [for i in range(s.zones) : aws_subnet.private["${site}-${i}"].id] }
  roles = {
    control = ["eks.amazonaws.com", "AmazonEKSClusterPolicy"]
    node    = ["ec2.amazonaws.com", "AmazonEKSWorkerNodePolicy"]
    volume  = ["pods.eks.amazonaws.com", "service-role/AmazonEBSCSIDriverPolicy"]
  }
}

resource "aws_iam_role" "eks" {
  for_each = local.roles
  name     = "${local.name}-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = each.value[0] }
      Action    = each.key == "volume" ? ["sts:AssumeRole", "sts:TagSession"] : ["sts:AssumeRole"]
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks" {
  for_each   = local.roles
  role       = aws_iam_role.eks[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/${each.value[1]}"
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each   = toset(["AmazonEC2ContainerRegistryPullOnly", "AmazonEKS_CNI_Policy"])
  role       = aws_iam_role.eks["node"].name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

resource "aws_eks_cluster" "site" {
  for_each = var.sites
  region   = each.value.region
  name     = "${local.name}-${each.key}"
  version  = var.kubernetes_version
  role_arn = aws_iam_role.eks["control"].arn
  vpc_config {
    subnet_ids              = local.subnets[each.key]
    endpoint_private_access = true
    endpoint_public_access  = false
  }
  depends_on = [aws_iam_role_policy_attachment.eks]
}

resource "aws_eks_node_group" "zone" {
  for_each        = local.workers
  region          = each.value.region
  cluster_name    = aws_eks_cluster.site[each.value.site].name
  node_group_name = each.key
  node_role_arn   = aws_iam_role.eks["node"].arn
  subnet_ids      = [aws_subnet.private[each.key].id]
  instance_types  = [each.value.instance]
  disk_size       = each.value.disk_gib
  scaling_config {
    desired_size = each.value.workers_per_zone
    min_size     = each.value.workers_per_zone
    max_size     = each.value.workers_per_zone
  }
  depends_on = [aws_iam_role_policy_attachment.node, aws_route.egress, aws_route_table_association.private, aws_route_table_association.public]
}

resource "aws_eks_addon" "identity" {
  for_each     = var.sites
  region       = each.value.region
  cluster_name = aws_eks_cluster.site[each.key].name
  addon_name   = "eks-pod-identity-agent"
  depends_on   = [aws_eks_node_group.zone]
}

resource "aws_eks_addon" "ebs" {
  for_each     = var.sites
  region       = each.value.region
  cluster_name = aws_eks_cluster.site[each.key].name
  addon_name   = "aws-ebs-csi-driver"
  pod_identity_association {
    service_account = "ebs-csi-controller-sa"
    role_arn        = aws_iam_role.eks["volume"].arn
  }
  depends_on = [aws_eks_addon.identity]
}

resource "aws_eks_addon" "metrics" {
  for_each     = { for k, s in var.sites : k => s if local.prod && contains(["eu", "dr"], k) }
  region       = each.value.region
  cluster_name = aws_eks_cluster.site[each.key].name
  addon_name   = "metrics-server"
  depends_on   = [aws_eks_node_group.zone]
}
