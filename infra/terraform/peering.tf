# Only the two European VPCs need to reach the remote probe endpoints.
locals {
  links = local.prod ? {
    eu-us = ["eu", "us"], eu-asia = ["eu", "asia"],
    dr-us = ["dr", "us"], dr-asia = ["dr", "asia"]
  } : {}
  routes = merge([for link, pair in local.links : {
    for z, az in local.zones : "${link}-${z}" => {
      link   = link
      zone   = z
      region = az.region
      target = var.sites[pair[0] == az.site ? pair[1] : pair[0]].cidr
    } if contains(pair, az.site)
  }]...)
}

resource "aws_vpc_peering_connection" "probe" {
  for_each    = local.links
  region      = var.sites[each.value[0]].region
  peer_region = var.sites[each.value[1]].region
  vpc_id      = aws_vpc.site[each.value[0]].id
  peer_vpc_id = aws_vpc.site[each.value[1]].id
  auto_accept = false
}

resource "aws_vpc_peering_connection_accepter" "probe" {
  for_each                  = local.links
  region                    = var.sites[each.value[1]].region
  vpc_peering_connection_id = aws_vpc_peering_connection.probe[each.key].id
  auto_accept               = true
}

resource "aws_route" "peer" {
  for_each                  = local.routes
  region                    = each.value.region
  route_table_id            = aws_route_table.private[each.value.zone].id
  destination_cidr_block    = each.value.target
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.probe[each.value.link].id
}
