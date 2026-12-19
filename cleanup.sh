#!/usr/bin/env bash
# DOP Lab01 cleanup
# 用法：
#   chmod +x cleanup.sh
#   ./cleanup.sh
# 如变量不是默认值，可先 export 或命令行指定：
#   P=saalab01 REGION=us-east-1 ./cleanup.sh

set -uo pipefail

REGION="${REGION:-us-east-1}"
P="${P:-saalab01}"

ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"

SRC_BUCKET="${SRC_BUCKET:-$P-src-$ACCOUNT_ID}"
ART_BUCKET="${ART_BUCKET:-$P-artifacts-$ACCOUNT_ID}"
DEP_BUCKET="${DEP_BUCKET:-$P-deploy-$ACCOUNT_ID}"

PROJECT_NAME="${PROJECT_NAME:-$P-build}"
PIPELINE_NAME="${PIPELINE_NAME:-$P-pipeline}"

CP_ROLE_NAME="${CP_ROLE_NAME:-$P-codepipeline-role}"
CB_ROLE_NAME="${CB_ROLE_NAME:-$P-codebuild-role}"
EVENTS_ROLE_NAME="${EVENTS_ROLE_NAME:-$P-events-role}"

log() {
  echo "[cleanup] $*"
}

# ------------------------------------------------------------
# 1. 先删 CodePipeline
#    原因：流水线引用 CodeBuild 项目、角色、artifact/source 桶
# ------------------------------------------------------------
log "1/7 Delete CodePipeline: $PIPELINE_NAME"
aws codepipeline delete-pipeline \
  --region "$REGION" \
  --name "$PIPELINE_NAME" >/dev/null 2>&1 || log "pipeline not found or already deleted"

# ------------------------------------------------------------
# 2. 删除 EventBridge 目标和规则
#    原因：规则 target 引用 CodePipeline 和 Events role
#    控制台自动生成的规则名可能不是 $P-s3-source-rule，
#    这里按名字包含 $P 的规则一起清理
# ------------------------------------------------------------
log "2/7 Delete EventBridge targets and rules"
for rule in $(aws events list-rules \
  --region "$REGION" \
  --query "Rules[?contains(Name, '$P')].Name" \
  --output text 2>/dev/null || true); do

  log "  rule: $rule"

  for id in $(aws events list-targets-by-rule \
    --region "$REGION" \
    --rule "$rule" \
    --query 'Targets[].Id' \
    --output text 2>/dev/null || true); do
    aws events remove-targets \
      --region "$REGION" \
      --rule "$rule" \
      --ids "$id" >/dev/null 2>&1 || true
  done

  aws events delete-rule \
    --region "$REGION" \
    --name "$rule" >/dev/null 2>&1 || true
done

# ------------------------------------------------------------
# 3. 删除 CodeBuild 项目
#    原因：项目引用 CodeBuild role 和日志组
# ------------------------------------------------------------
log "3/7 Delete CodeBuild project: $PROJECT_NAME"
aws codebuild delete-project \
  --region "$REGION" \
  --name "$PROJECT_NAME" >/dev/null 2>&1 || log "codebuild project not found or already deleted"

# ------------------------------------------------------------
# 4. 删除 CodeBuild CloudWatch 日志组
# ------------------------------------------------------------
log "4/7 Delete CodeBuild log group"
aws logs delete-log-group \
  --region "$REGION" \
  --log-group-name "/aws/codebuild/$PROJECT_NAME" >/dev/null 2>&1 || true

# ------------------------------------------------------------
# 5. 删除三个 S3 桶
#    注意：Source 桶开启了 Versioning，
#    必须同时删除所有 Versions 和 DeleteMarkers，否则 rb 会失败
# ------------------------------------------------------------
empty_and_delete_bucket() {
  local bucket="$1"

  if ! aws s3api head-bucket --bucket "$bucket" --region "$REGION" >/dev/null 2>&1; then
    log "  bucket not found: $bucket"
    return 0
  fi

  log "  emptying bucket: $bucket"

  # 删除所有对象版本
  while IFS=$'\t' read -r key version_id; do
    [ -z "${key:-}" ] && continue
    aws s3api delete-object \
      --bucket "$bucket" \
      --key "$key" \
      --version-id "$version_id" \
      --region "$REGION" >/dev/null 2>&1 || true
  done < <(aws s3api list-object-versions \
    --bucket "$bucket" \
    --region "$REGION" \
    --query 'Versions[].[Key,VersionId]' \
    --output text 2>/dev/null || true)

  # 删除所有 DeleteMarker
  while IFS=$'\t' read -r key version_id; do
    [ -z "${key:-}" ] && continue
    aws s3api delete-object \
      --bucket "$bucket" \
      --key "$key" \
      --version-id "$version_id" \
      --region "$REGION" >/dev/null 2>&1 || true
  done < <(aws s3api list-object-versions \
    --bucket "$bucket" \
    --region "$REGION" \
    --query 'DeleteMarkers[].[Key,VersionId]' \
    --output text 2>/dev/null || true)

  # 兜底：非版本化对象
  aws s3 rm "s3://$bucket" \
    --recursive \
    --region "$REGION" >/dev/null 2>&1 || true

  # 删桶
  aws s3 rb "s3://$bucket" \
    --region "$REGION" >/dev/null 2>&1 || log "  failed to delete bucket, check manually: $bucket"
}

log "5/7 Delete S3 buckets"
empty_and_delete_bucket "$SRC_BUCKET"
empty_and_delete_bucket "$ART_BUCKET"
empty_and_delete_bucket "$DEP_BUCKET"

# ------------------------------------------------------------
# 6. 删除 IAM 角色
#    原因：前面已删除所有引用这些角色的资源
#    先 detach 托管策略、删除 inline policy，再 delete role
# ------------------------------------------------------------
detach_and_delete_role() {
  local role="$1"

  if ! aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    log "  role not found: $role"
    return 0
  fi

  log "  deleting role: $role"

  for policy_arn in $(aws iam list-attached-role-policies \
    --role-name "$role" \
    --query 'AttachedPolicies[].PolicyArn' \
    --output text 2>/dev/null || true); do
    aws iam detach-role-policy \
      --role-name "$role" \
      --policy-arn "$policy_arn" >/dev/null 2>&1 || true
  done

  for policy_name in $(aws iam list-role-policies \
    --role-name "$role" \
    --query 'PolicyNames[]' \
    --output text 2>/dev/null || true); do
    aws iam delete-role-policy \
      --role-name "$role" \
      --policy-name "$policy_name" >/dev/null 2>&1 || true
  done

  aws iam delete-role \
    --role-name "$role" >/dev/null 2>&1 || log "  failed to delete role, check manually: $role"
}

log "6/7 Delete IAM roles"
detach_and_delete_role "$CP_ROLE_NAME"
detach_and_delete_role "$CB_ROLE_NAME"
detach_and_delete_role "$EVENTS_ROLE_NAME"

# ------------------------------------------------------------
# 7. 清理本地临时文件（可选）
# ------------------------------------------------------------
log "7/7 Clean local temp files"
rm -rf "/tmp/$P-src" 2>/dev/null || true
rm -f "/tmp/$P-pipeline.json" 2>/dev/null || true
rm -f "/tmp/$P-cp-trust.json" 2>/dev/null || true
rm -f "/tmp/$P-cb-trust.json" 2>/dev/null || true
rm -f "/tmp/$P-events-trust.json" 2>/dev/null || true
rm -f "/tmp/$P-events-policy.json" 2>/dev/null || true
rm -f "/tmp/$P-event-pattern.json" 2>/dev/null || true

log "Done."
