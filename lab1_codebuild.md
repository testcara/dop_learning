# DOP Lab01：CodeBuild 单项目手动构建（S3 Source → S3 Artifact）

> 目标：只创建一个 CodeBuild 项目，手动触发构建，跑通  
> `S3 source.zip → CodeBuild(pytest) → S3 artifact`  
> 理解 `buildspec.yml`、S3 Source、CodeBuild 服务角色、CloudWatch Logs、Artifact、构建失败诊断。  
> 区域：`us-east-1`  
> 规格：`BUILD_GENERAL1_SMALL`（3 GB memory / 2 vCPU）  
> 说明：本 Lab 不创建 CodePipeline、不创建 EventBridge、不创建审批。  
> IAM 为实验简化使用托管策略；生产应使用最小权限自建策略。

---

## 0. 本 Lab 边界

本 Lab 只做：

```text
S3 Source Bucket
  source.zip
      │
      ▼
CodeBuild Project
  buildspec.yml
  install → pre_build → build → artifacts
      │
      ▼
S3 Artifact Bucket
  build-output.zip
```

明确不做：

- 不创建 CodePipeline
- 不创建 EventBridge 规则
- 不创建 Manual Approval
- CodeBuild 项目的 Source 直接选 **Amazon S3**
- 不要选 CodePipeline，也不要选 No source

> CodeBuild 控制台手动新建项目时，Source 里没有 CodePipeline 选项，这是正常的。  
> 本 Lab 用 S3 Source，控制台和 CLI 都能完成。

---

## 1. 前置检查与变量

```bash
cd ~/workspaces/ssa
source .venv/bin/activate

export REGION=us-east-1
export P=dop01
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

export SRC_BUCKET=$P-src-$ACCOUNT_ID
export ART_BUCKET=$P-artifacts-$ACCOUNT_ID

export PROJECT_NAME=$P-build
export CB_ROLE_NAME=$P-codebuild-role
export CB_ROLE_ARN=arn:aws:iam::$ACCOUNT_ID:role/$CB_ROLE_NAME

echo "ACCOUNT_ID=$ACCOUNT_ID"
echo "SRC_BUCKET=$SRC_BUCKET"
echo "ART_BUCKET=$ART_BUCKET"
echo "PROJECT_NAME=$PROJECT_NAME"
echo "CB_ROLE_ARN=$CB_ROLE_ARN"

aws codebuild list-projects --region $REGION
```

如果之前跑过 Lab1，先执行第 11 节清理。

---

## 2. 创建 S3 桶

| 桶 | 用途 |
|---|---|
| `$SRC_BUCKET` | 存放 `source.zip`，作为 CodeBuild Source |
| `$ART_BUCKET` | 存放 CodeBuild 输出 artifact |

```bash
for b in $SRC_BUCKET $ART_BUCKET; do
  aws s3 mb "s3://$b" --region $REGION || true

  aws s3api put-public-access-block \
    --bucket "$b" \
    --region $REGION \
    --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
done

# Lab1 手动触发构建不需要版本控制；
# 但建议开启，方便后续 Lab2 复用，也能观察版本管理。
aws s3api put-bucket-versioning \
  --bucket $SRC_BUCKET \
  --region $REGION \
  --versioning-configuration Status=Enabled

aws s3api get-bucket-versioning --bucket $SRC_BUCKET --region $REGION
```

---

## 3. 准备源码包

`buildspec.yml` 必须位于 zip 根目录。

```bash
rm -rf /tmp/$P-src
mkdir -p /tmp/$P-src
cd /tmp/$P-src

cat > app.py <<'EOF'
def add(a, b):
    return a + b
EOF

cat > test_app.py <<'EOF'
from app import add

def test_add():
    assert add(2, 3) == 5
EOF

cat > requirements.txt <<'EOF'
pytest==8.2.0
EOF

cat > buildspec.yml <<'EOF'
version: 0.2

phases:
  install:
    runtime-versions:
      python: 3.11
  pre_build:
    commands:
      - echo "Installing deps"
      - pip install -r requirements.txt
  build:
    commands:
      - echo "Running unit tests"
      - pytest -q
      - echo "Tests passed"

artifacts:
  files:
    - '**/*'
EOF

rm -f source.zip
zip -r source.zip app.py test_app.py requirements.txt buildspec.yml
unzip -l source.zip

cd ~/workspaces/ssa
```

上传源码：

```bash
aws s3 cp /tmp/$P-src/source.zip s3://$SRC_BUCKET/source.zip --region $REGION
aws s3 ls s3://$SRC_BUCKET/ --region $REGION
```

关键检查：

```text
source.zip
  ├── app.py
  ├── test_app.py
  ├── requirements.txt
  └── buildspec.yml
```

不能是：

```text
source.zip
  └── src/
        └── buildspec.yml
```

---

## 4. 创建 CodeBuild 服务角色

### 4.1 CLI 创建角色

```bash
cat > /tmp/$P-cb-trust.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {"Service": "codebuild.amazonaws.com"},
      "Action": "sts:AssumeRole"
    }
  ]
}
EOF

aws iam create-role \
  --role-name $CB_ROLE_NAME \
  --assume-role-policy-document file:///tmp/$P-cb-trust.json \
  --query 'Role.Arn' --output text || true

aws iam attach-role-policy \
  --role-name $CB_ROLE_NAME \
  --policy-arn arn:aws:iam::aws:policy/AWSCodeBuildAdminAccess || true

aws iam attach-role-policy \
  --role-name $CB_ROLE_NAME \
  --policy-arn arn:aws:iam::aws:policy/AmazonS3FullAccess || true

aws iam attach-role-policy \
  --role-name $CB_ROLE_NAME \
  --policy-arn arn:aws:iam::aws:policy/CloudWatchLogsFullAccess || true

sleep 10
```

### 4.2 控制台对照

1. IAM → **Roles → Create role**
2. Trusted entity type：**AWS service**
3. Use case：**CodeBuild**
4. 附加策略：
   - `AWSCodeBuildAdminAccess`
   - `AmazonS3FullAccess`
   - `CloudWatchLogsFullAccess`
5. Role name：`dop01-codebuild-role`
6. Create role

> 考试口径：CodeBuild 服务角色至少需要：
> - 读 Source S3 对象
> - 写 Artifact S3 对象
> - 写 CloudWatch Logs
> - 创建/写入 CodeBuild 日志组  
> 本 Lab 用托管策略简化；生产应自建最小权限策略。

---

## 5. 创建 CodeBuild 项目

### 5.1 CLI 创建项目

```bash
aws codebuild create-project --region $REGION \
  --name $PROJECT_NAME \
  --source type=S3,location=$SRC_BUCKET/source.zip \
  --artifacts type=S3,location=$ART_BUCKET,name=build-output,packaging=ZIP \
  --environment type=LINUX_CONTAINER,image=aws/codebuild/standard:7.0,computeType=BUILD_GENERAL1_SMALL \
  --service-role $CB_ROLE_ARN
```

验证：

```bash
aws codebuild batch-get-projects --region $REGION \
  --names $PROJECT_NAME \
  --query 'projects[0].{Name:name,Source:source.type,Location:source.location,Artifacts:artifacts.type,ArtifactLocation:artifacts.location,Image:environment.image,Compute:environment.computeType,Role:serviceRole}' \
  --output table
```

预期看到：

```text
Source = S3
Location = dop01-src-<account>/source.zip
Artifacts = S3
Image = aws/codebuild/standard:7.0
Compute = BUILD_GENERAL1_SMALL
```

### 5.2 控制台对照

1. CodeBuild 控制台 → **Create build project**
2. Project name：`dop01-build`
3. Source provider：**Amazon S3**
   - Bucket：`dop01-src-<account-id>`
   - S3 object key：`source.zip`
4. Environment：
   - Managed image
   - OS：Ubuntu
   - Runtime：Python 3.11
   - Image：`aws/codebuild/standard:7.0`
   - Compute：`3 GB memory, 2 vCPUs`
5. Buildspec：
   - 选 **Use a buildspec file**
   - Buildspec name：`buildspec.yml`
6. Artifacts：
   - Type：**Amazon S3**
   - Bucket name：`dop01-artifacts-<account-id>`
   - Name：`build-output`
   - Artifacts packaging：**ZIP**
7. Service role：
   - 选 **Existing service role**
   - Role ARN：`dop01-codebuild-role`
8. Create build project

> 注意：Lab1 的 Source 是 **Amazon S3**，不是 CodePipeline。  
> CodeBuild 控制台手动新建时没有 CodePipeline 这个 Source 选项。

---

## 6. 第一次构建：成功路径

### 6.1 手动启动构建

```bash
BUILD_ID=$(aws codebuild start-build \
  --region $REGION \
  --project-name $PROJECT_NAME \
  --query 'build.id' \
  --output text)

echo "BUILD_ID=$BUILD_ID"
```

等待构建结束：

```bash
for i in $(seq 1 60); do
  STATUS=$(aws codebuild batch-get-builds \
    --region $REGION \
    --ids "$BUILD_ID" \
    --query 'builds[0].buildStatus' \
    --output text)

  echo "Build status: $STATUS"

  case "$STATUS" in
    SUCCEEDED|FAILED|FAULT|STOPPED|TIMED_OUT)
      break
      ;;
  esac

  sleep 10
done
```

查看阶段状态：

```bash
aws codebuild batch-get-builds \
  --region $REGION \
  --ids "$BUILD_ID" \
  --query 'builds[0].phases[].{Phase:phaseType,Status:phaseStatus}' \
  --output table
```

预期：

| Phase | Status |
|---|---|
| SUBMITTED | SUCCEEDED |
| QUEUED | SUCCEEDED |
| PROVISIONING | SUCCEEDED |
| DOWNLOAD_SOURCE | SUCCEEDED |
| INSTALL | SUCCEEDED |
| PRE_BUILD | SUCCEEDED |
| BUILD | SUCCEEDED |
| UPLOAD_ARTIFACTS | SUCCEEDED |
| FINALIZING | SUCCEEDED |

### 6.2 查看日志

```bash
aws logs tail "/aws/codebuild/$PROJECT_NAME" \
  --region $REGION \
  --since 10m
```

日志里应看到：

```text
Installing deps
Running unit tests
...
1 passed
Tests passed
```

控制台对照：

1. CodeBuild 项目页 → **Build history**
2. 点最新 build
3. 查看 **Build logs**
4. 确认 `pytest -q` 通过

### 6.3 查看 Artifact

```bash
aws s3 ls s3://$ART_BUCKET/ --region $REGION
```

预期看到类似：

```text
build-output.zip
```

如果控制台里 Artifacts name 填了 `build-output`，打包类型为 ZIP，通常会出现 `build-output.zip`。

---

## 7. 第二次构建：故意让单元测试失败

### 7.1 改坏代码并重新上传

```bash
cd /tmp/$P-src

cat > app.py <<'EOF'
def add(a, b):
    return a + b + 1   # 故意写错
EOF

rm -f source.zip
zip -r source.zip app.py test_app.py requirements.txt buildspec.yml

cd ~/workspaces/ssa

aws s3 cp /tmp/$P-src/source.zip s3://$SRC_BUCKET/source.zip --region $REGION
```

### 7.2 手动触发构建

```bash
BUILD_ID=$(aws codebuild start-build \
  --region $REGION \
  --project-name $PROJECT_NAME \
  --query 'build.id' \
  --output text)

echo "BUILD_ID=$BUILD_ID"

for i in $(seq 1 60); do
  STATUS=$(aws codebuild batch-get-builds \
    --region $REGION \
    --ids "$BUILD_ID" \
    --query 'builds[0].buildStatus' \
    --output text)

  echo "Build status: $STATUS"

  case "$STATUS" in
    SUCCEEDED|FAILED|FAULT|STOPPED|TIMED_OUT)
      break
      ;;
  esac

  sleep 10
done
```

预期：

```text
Build status: FAILED
```

查看失败阶段：

```bash
aws codebuild batch-get-builds \
  --region $REGION \
  --ids "$BUILD_ID" \
  --query 'builds[0].phases[].{Phase:phaseType,Status:phaseStatus}' \
  --output table
```

预期 `BUILD` 阶段为 `FAILED`。

查看日志：

```bash
aws logs tail "/aws/codebuild/$PROJECT_NAME" \
  --region $REGION \
  --since 10m
```

日志中应看到 `pytest` 失败，例如：

```text
assert (2 + 3 + 1) == 5
E   assert 6 == 5
1 failed
```

### 7.3 观察点

- Build 失败时，`UPLOAD_ARTIFACTS` 不会成功执行。
- Artifact 桶中上一次成功的 `build-output.zip` 可能仍然存在。
- 这正是 CI 门禁的基础：测试失败 → 构建失败 → 不产出新 artifact。

---

## 8. 观察细节与考点映射

```bash
# 构建历史
aws codebuild list-builds-for-project \
  --region $REGION \
  --project-name $PROJECT_NAME \
  --max-items 5 \
  --query 'ids' \
  --output text

# 某个 build 的详情
aws codebuild batch-get-builds \
  --region $REGION \
  --ids "$BUILD_ID" \
  --query 'builds[0].{Status:buildStatus,Source:source,Artifacts:artifacts,Logs:logs}' \
  --output json

# 日志组
aws logs describe-log-groups \
  --region $REGION \
  --log-group-name-prefix "/aws/codebuild/$PROJECT_NAME"
```

| 考点 | 本 Lab 观察点 |
|---|---|
| buildspec phases | `install / pre_build / build / artifacts` |
| S3 Source | CodeBuild 从 `$SRC_BUCKET/source.zip` 拉源码 |
| buildspec 位置 | `buildspec.yml` 必须在 zip 根目录 |
| IAM service role | CodeBuild role 需要 S3 读、S3 写、CloudWatch Logs |
| CloudWatch Logs | `/aws/codebuild/$PROJECT_NAME` |
| Artifact | 成功后输出 `build-output.zip` |
| 失败诊断 | pytest 失败 → BUILD 阶段 FAILED |
| Source 类型 | Lab1 用 `S3`，不是 `CODEPIPELINE` |

---

## 9. 常见故障排查

| 现象 | 可能原因 | 修复 |
|---|---|---|
| `YAML_FILE_ERROR` | `buildspec.yml` 不在 zip 根目录 | 重新打包，根目录直接放 buildspec |
| `DOWNLOAD_SOURCE` 失败 | S3 object key 写错 | 确认 key 是 `source.zip` |
| `pip install` 失败 | 网络或 requirements 写错 | 查看日志，确认依赖版本 |
| `pytest` 找不到 | 没安装 pytest | 检查 `requirements.txt` 和 `pre_build` |
| 日志组不存在 | 角色没有 CloudWatch Logs 权限 | 附加 `CloudWatchLogsFullAccess` |
| 上传 artifact 失败 | 角色没有 S3 写权限 | 附加 `AmazonS3FullAccess` 或最小权限 |
| 控制台 Source 找不到 CodePipeline | 正常现象 | Lab1 选 Amazon S3 |
| 构建一直 QUEUED | 并发或配额 | 等待或检查 CodeBuild quotas |

---

## 10. 完成标准

你能亲眼确认并解释以下 5 点：

1. `source.zip` 根目录有 `buildspec.yml`，CodeBuild 能正常下载源码。
2. 第一次构建 `SUCCEEDED`，日志中 `pytest` 通过。
3. Artifact 桶中出现 `build-output.zip`。
4. 改坏 `app.py` 后构建 `FAILED`，日志中能看到断言失败。
5. 能说明 CodeBuild 服务角色为什么需要 S3 和 CloudWatch Logs 权限。

---

## 11. 清理脚本

保存为 `cleanup-lab1.sh`：

```bash
#!/usr/bin/env bash
# DOP Lab01 cleanup
set -uo pipefail

REGION="${REGION:-us-east-1}"
P="${P:-dop01}"

ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"

SRC_BUCKET="${SRC_BUCKET:-$P-src-$ACCOUNT_ID}"
ART_BUCKET="${ART_BUCKET:-$P-artifacts-$ACCOUNT_ID}"

PROJECT_NAME="${PROJECT_NAME:-$P-build}"
CB_ROLE_NAME="${CB_ROLE_NAME:-$P-codebuild-role}"

log() {
  echo "[cleanup-lab1] $*"
}

# 1. 删除 CodeBuild 项目
log "1/4 Delete CodeBuild project: $PROJECT_NAME"
aws codebuild delete-project \
  --region "$REGION" \
  --name "$PROJECT_NAME" >/dev/null 2>&1 || true

# 2. 删除 CodeBuild 日志组
log "2/4 Delete CodeBuild log group"
aws logs delete-log-group \
  --region "$REGION" \
  --log-group-name "/aws/codebuild/$PROJECT_NAME" >/dev/null 2>&1 || true

# 3. 删除 S3 桶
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

  # 兜底删除非版本化对象
  aws s3 rm "s3://$bucket" \
    --recursive \
    --region "$REGION" >/dev/null 2>&1 || true

  aws s3 rb "s3://$bucket" \
    --region "$REGION" >/dev/null 2>&1 || log "  failed to delete bucket: $bucket"
}

log "3/4 Delete S3 buckets"
empty_and_delete_bucket "$SRC_BUCKET"
empty_and_delete_bucket "$ART_BUCKET"

# 4. 删除 IAM 角色
log "4/4 Delete IAM role: $CB_ROLE_NAME"

if aws iam get-role --role-name "$CB_ROLE_NAME" >/dev/null 2>&1; then
  for policy_arn in $(aws iam list-attached-role-policies \
    --role-name "$CB_ROLE_NAME" \
    --query 'AttachedPolicies[].PolicyArn' \
    --output text 2>/dev/null || true); do
    aws iam detach-role-policy \
      --role-name "$CB_ROLE_NAME" \
      --policy-arn "$policy_arn" >/dev/null 2>&1 || true
  done

  for policy_name in $(aws iam list-role-policies \
    --role-name "$CB_ROLE_NAME" \
    --query 'PolicyNames[]' \
    --output text 2>/dev/null || true); do
    aws iam delete-role-policy \
      --role-name "$CB_ROLE_NAME" \
      --policy-name "$policy_name" >/dev/null 2>&1 || true
  done

  aws iam delete-role \
    --role-name "$CB_ROLE_NAME" >/dev/null 2>&1 || true
fi

# 5. 清理本地临时文件
rm -rf "/tmp/$P-src" 2>/dev/null || true
rm -f "/tmp/$P-cb-trust.json" 2>/dev/null || true

log "Done."
```

执行：

```bash
chmod +x cleanup-lab1.sh
./cleanup-lab1.sh
```