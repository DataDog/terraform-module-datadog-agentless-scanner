locals {
  dd_tags = {
    Datadog                     = "true"
    DatadogAgentlessScanner     = "true"
    datadog_integration_managed = "true"
  }
}

data "aws_partition" "current" {}

data "aws_iam_policy_document" "assume_role_policy" {
  statement {
    sid     = "EC2AssumeRole"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.${data.aws_partition.current.dns_suffix}"]
    }

    // Enforce that the role can only be assumed by an instance with the right tags.
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/DatadogAgentlessScanner"
      values   = ["true"]
    }
  }
}

resource "aws_iam_role" "role" {
  name        = var.iam_role_name
  path        = var.iam_role_path
  description = "Role used by the Datadog agentless scanner instance"

  assume_role_policy = data.aws_iam_policy_document.assume_role_policy.json

  tags = merge(var.tags, local.dd_tags)
}

resource "aws_iam_instance_profile" "profile" {
  role = aws_iam_role.role.name

  name = var.iam_role_name
  path = var.iam_role_path

  tags = merge(var.tags, local.dd_tags)
}

data "aws_iam_policy_document" "scanner_policy_document" {
  statement {
    sid       = "AssumeCrossAccountScanningRole"
    effect    = "Allow"
    actions   = ["sts:AssumeRole"]
    resources = var.account_roles
  }

  # Denying the ability to assume roles outside of the specified OU paths.
  # Variable account_org_paths defaults to ["*"] which allows the role to be
  # assumed from any OU
  statement {
    sid       = "EC2DenyAssumeRoleOutsideOUs"
    actions   = ["sts:AssumeRole"]
    effect    = "Deny"
    resources = ["arn:aws:iam::*:*"]
    condition {
      test     = "ForAllValues:StringNotLike"
      variable = "aws:ResourceOrgPaths"
      values   = var.account_org_paths
    }
  }

  statement {
    sid       = "ReadSecret"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = var.api_key_secret_arns
  }

  dynamic "statement" {
    for_each = var.api_key_secret_kms_key_arns

    content {
      sid       = "DecryptSecret"
      actions   = ["kms:Decrypt"]
      resources = [statement.value]
    }
  }
}

resource "aws_iam_policy" "scanner_policy" {
  name   = var.iam_policy_name
  path   = var.iam_policy_path
  policy = data.aws_iam_policy_document.scanner_policy_document.json
}

resource "aws_iam_role_policy_attachment" "attachment" {
  policy_arn = aws_iam_policy.scanner_policy.arn
  role       = aws_iam_role.role.name
}

resource "aws_iam_role_policy_attachment" "ssm-attachment" {
  count = var.enable_ssm ? 1 : 0

  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  role       = aws_iam_role.role.name
}
