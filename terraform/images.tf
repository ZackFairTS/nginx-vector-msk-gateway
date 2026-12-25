# nginx / Vector 两个镜像：ECR 仓库 + 本机 docker 构建（linux/arm64）。对应 ./deploy.sh images。

locals {
  build_images = var.nginx_image == ""
  image_names  = local.build_images ? toset(["nginx", "vector"]) : toset([])
  gateway_dir  = "${path.module}/../gateway"

  # 用 gateway/ 目录内容的哈希做标签（和 deploy.sh 算出来的一样）：配置一改，标签就变，
  # apply 时会重新构建镜像并滚动发布
  image_tag = substr(sha256(join("", [
    for f in ["Dockerfile.nginx", "nginx.conf", "Dockerfile.vector", "vector.yaml"] : file("${local.gateway_dir}/${f}")
  ])), 0, 12)

  registry = "${local.account}.dkr.ecr.${var.region}.amazonaws.com"
  images = local.build_images ? {
    nginx  = "${aws_ecr_repository.gateway["nginx"].repository_url}:${local.image_tag}"
    vector = "${aws_ecr_repository.gateway["vector"].repository_url}:${local.image_tag}"
    } : {
    nginx  = var.nginx_image
    vector = var.vector_image
  }
}

resource "aws_ecr_repository" "gateway" {
  for_each     = local.image_names
  name         = "${var.name}/${each.key}"
  force_delete = true # destroy 时连镜像一起删

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "terraform_data" "image" {
  for_each         = local.image_names
  triggers_replace = [local.image_tag, aws_ecr_repository.gateway[each.key].repository_url]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
      docker buildx build --platform linux/arm64 -f "$DIR/Dockerfile.$IMAGE" -t "$REPO:$TAG" --push "$DIR/"
    EOT
    environment = {
      REGION   = var.region
      REGISTRY = local.registry
      DIR      = local.gateway_dir
      IMAGE    = each.key
      REPO     = aws_ecr_repository.gateway[each.key].repository_url
      TAG      = local.image_tag
    }
  }
}
