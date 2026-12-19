# DOP Lab02：最小 CodePipeline（S3 → CodeBuild → S3）

> 目标：在 Lab01 的单 CodeBuild 基础上，接入一条最小 CodePipeline，跑通  
> `Source(S3) → Build(CodeBuild) → Deploy(S3)`  
> 重点理解：**Stage/Action 编排、Artifact 按 `PipelineExecutionId` 隔离存储、事件驱动触发、CodePipeline 变量、两个独立服务角色**。  
> 区域：`us-east-1`  
> 说明：本 Lab **不做** Manual Approval、不做通知、不做 IaC。  
> IAM 为实验简化使用托管策略；生产应使用最小权限自建策略。

---

## 0. 本 Lab 与 Lab01 的关键差异

| 维度 | Lab01 | Lab02 |
|---|---|---|
| 触发方式 | 手动 `start-build` | **S3 ObjectCreated → EventBridge 自动触发** |
| S3 Source 版本控制 | 开了但没被用 | **必须开启**，S3 Source Action 依赖 Versioning 检测变更 |
| Artifact 存储 | `s3://art-bucket/build-output.zip` 固定 key，每次覆盖 | `s3://art-bucket/<pipeline>/<artifact>/<executionId>/...`，**每次执行独立目录** |
| Artifact 可追溯 | 无 | 有，可按 `PipelineExecutionId` 追溯任意一次 |
| 下游消费 | 无 | Deploy 的 `inputArtifacts` = Build 的 `outputArtifacts` |
| 部署目标是否保留历史 | 不涉及 | 默认 `build/latest` 覆盖；本 Lab 用 `#{codepipeline.PipelineExecutionId}` 保留历史 |
| IAM 角色数量 | 1 个（CodeBuild） | **2 个**（CodePipeline role + CodeBuild role，独立信任） |

> 关键认知：**“一个 build 对应一个 artifact 目录”是 CodePipeline 的模型，不是 CodeBuild 的。**  
> Lab02 会让你亲眼看到 artifact store 里出现多级目录。

---

## 1. 实验架构

```text
S3 Source Bucket
  source.zip
      │  ObjectCreated 事件
      ▼
EventBridge Rule
      │  StartPipelineExecution
      ▼
CodePipeline: dop01-pipeline
  │
  ├─ Stage: Source
  │    Action: S3Source (provider=S3, version=1)
  │    OutputArtifact: SourceOutput
  │
  ├─ Stage: Build
  │    Action: UnitTest (provider=CodeBuild)
  │    InputArtifact:  SourceOutput
  │    OutputArtifact: BuildOutput
  │
  └─ Stage: Deploy
       Action: PublishArtifact (provider=S3)
       InputArtifact: BuildOutput
       ObjectKey: build/#{codepipeline.PipelineExecutionId}/build-output.zip
       ▼
S3 Deploy Bucket
  build/<execution-id-1>/build-output.zip
  build/<execution-id-2>/build-output.zip
  ...
```

---

## 2. 前置检查与变量

```bash
cd ~/workspaces/ssa
source .venv/bin/activate

export REGION=us-east-1
export P=dop01
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

export SRC_BUCKET=$P-src-$ACCOUNT_ID
export ART_BUCKET=$P-artifacts-$ACCOUNT_ID
export DEP_BUCKET=$P-deploy-$ACCOUNT_ID

export PROJECT_NAME=$P-build
export PIPELINE_NAME=$P-pipeline

export CB_ROLE_NAME=$P-codebuild-role
export CP_ROLE_NAME=$P-codepipeline-role

export CB_ROLE_ARN=arn:aws:iam::$ACCOUNT_ID:role/$CB_ROLE_NAME
export CP_ROLE_ARN=arn:aws:iam::$ACCOUNT_ID:role/$CP_ROLE_NAME

echo "ACCOUNT_ID=$ACCOUNT_ID"
echo "SRC_BUCKET=$SRC_BUCKET"
echo "ART_BUCKET=$ART_BUCKET"
echo "DEP_BUCKET=$DEP_BUCKET"

aws codepipeline list-pipelines --region $REGION
```

如果 Lab01 的 `$SRC_BUCKET` 和 `$ART_BUCKET` 仍然存在，可以直接复用；否则按第 3 节创建。

---

## 3. 准备 S3 桶与源码

### 3.1 创建三个桶（如果不存在）

| 桶 | 用途 |
|---|---|
| `$SRC_BUCKET` | 放 `source.zip`，作为流水线 Source |
| `$ART_BUCKET` | 流水线 artifact store |
| `$DEP_BUCKET` | 模拟部署目标 |

```bash
for b in $SRC_BUCKET $ART_BUCKET $DEP_BUCKET; do
  aws s3 mb "s3://$b" --region $REGION || true

  aws s3api put-public-access-block \
    --bucket "$b" \
    --region $REGION \
    --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
done

# Source 桶必须开启版本控制，否则 S3 Source Action 不工作
aws s3api put-bucket-versioning \
  --bucket $SRC_BUCKET \
  --region $REGION \
  --versioning-configuration Status=Enabled

aws s3api get-bucket-versioning --bucket $SRC_BUCKET --region $REGION
```

### 3.2 准备源码包（与 Lab01 相同）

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

上传源码（这会触发第一次自动执行，但先不要急，等流水线创建后再上传；这里可以先不传）：

```bash
# 先不上传，等流水线建好后再上传
# aws s3 cp /tmp/$P-src/source.zip s3://$SRC_BUCKET/source.zip --region $REGION
```

---

## 4. 创建两个 IAM 服务角色

> 考试重点：**CodePipeline role 和 CodeBuild role 是两个独立角色，各自信任对应服务。**  
> 本实验用托管策略简化；生产应使用最小权限自建策略（第 12 节给了参考方向）。

### 4.1 CodeBuild 服务角色（如果 Lab01 已有，可跳过）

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
```

### 4.2 CodePipeline 服务角色

```bash
cat > /tmp/$P-cp-trust.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {"Service": "codepipeline.amazonaws.com"},
      "Action": "sts:AssumeRole"
    }
  ]
}
EOF

aws iam create-role \
  --role-name $CP_ROLE_NAME \
  --assume-role-policy-document file:///tmp/$P-cp-trust.json \
  --query 'Role.Arn' --output text || true

aws iam attach-role-policy \
  --role-name $CP_ROLE_NAME \
  --policy-arn arn:aws:iam::aws:policy/AWSCodePipeline_FullAccess || true

sleep 10
```

> 生产最小权限提示（考试口径）：CodePipeline role 至少需要  
> `s3:GetBucketVersioning/GetBucketAcl/GetBucketLocation`（artifact bucket）、  
> `s3:PutObject/GetObject/GetObjectVersion`（artifact bucket）、  
> `codebuild:StartBuild/BatchGetBuilds`（Build project）、  
> `codepipeline:StartPipelineExecution`（用于 EventBridge 触发）。  
> 具体策略片段可参考 AWS 文档中的 CodePipeline service role policy[reference:0]。

---

## 5. 创建 CodeBuild 项目

> **关键：Lab02 的 CodeBuild 项目必须能被 CodePipeline 注入源码。**  
> 控制台手动新建 CodeBuild 项目时**没有** “CodePipeline” 这个 Source 选项，所以：
>
> - **推荐路径**：先创建流水线，在 Build stage 选择 **Create new build project**，AWS 会自动生成 Source=`CODEPIPELINE` 的项目。  
> - **备选路径**：用 CLI 直接创建 Source=`CODEPIPELINE` 的项目（控制台无法手动选，但 API 合法）。

### 5.1 CLI 创建（推荐，干净可控）

```bash
aws codebuild create-project --region $REGION \
  --name $PROJECT_NAME \
  --source type=CODEPIPELINE \
  --artifacts type=CODEPIPELINE \
  --environment type=LINUX_CONTAINER,image=aws/codebuild/standard:7.0,computeType=BUILD_GENERAL1_SMALL \
  --service-role $CB_ROLE_ARN
```

验证：

```bash
aws codebuild batch-get-projects --region $REGION \
  --names $PROJECT_NAME \
  --query 'projects[0].{Name:name,Source:source.type,Artifacts:artifacts.type,Role:serviceRole}' \
  --output table
```

预期看到：

```text
Source   = CODEPIPELINE
Artifacts = CODEPIPELINE
```

### 5.2 如果走控制台（备选：在流水线里创建）

1. 跳过本节，直接进入第 6 节创建流水线。
2. 在 Build stage 中选择 **Create new build project**。
3. Project name 填 `dop01-build`，其他保持默认。
4. 创建完成后，CodeBuild 项目的 Source 会自动显示为 **AWS CodePipeline**。

> 不要试图在 CodeBuild 控制台“Create build project”页面找 CodePipeline 选项——它不存在。  
> 这是设计使然，不是配置错误。

---

## 6. 创建流水线

### 6.1 方式 A：控制台创建（最直观，推荐首次学习）

1. 打开 CodePipeline 控制台 → **Create pipeline → Build custom pipeline**。
2. Pipeline name：`dop01-pipeline`。
3. Service role：选择 `dop01-codepipeline-role`。
4. Artifact store：**Custom location** → 选择 `dop01-artifacts-<account-id>`（不要用 Default，方便观察）。
5. **Add source stage**：
   - Provider：**Amazon S3**
   - Bucket：`dop01-src-<account-id>`
   - S3 object key：`source.zip`
   - Change detection：**CloudWatch Events / EventBridge（recommended）**
6. **Add build stage**：
   - Provider：**AWS CodeBuild**
   - Project name：`dop01-build`（如果不存在，点 Create project）
   - Input artifacts：`SourceArtifact`（控制台默认命名）
7. **Skip deploy stage**（先加一个 S3 Deploy）。
   - Add deploy stage → Provider：**Amazon S3**
   - Bucket：`dop01-deploy-<account-id>`
   - Object key：`build/#{codepipeline.PipelineExecutionId}/build-output.zip`
   - Extract file before deploy：**不勾**
   - Input artifacts：`BuildArtifact`（控制台默认命名）
8. Create pipeline。

> 控制台创建流水线时，AWS 会自动生成一条 **EventBridge 规则**，用于监听 S3 Source 桶的 ObjectCreated 事件[reference:1]。  
> 你不需要手动创建 EventBridge 规则。

### 6.2 方式 B：CLI 创建（适合自动化，但需要补 EventBridge 规则）

> 如果使用 CLI 创建流水线，**不会自动生成 EventBridge 规则**，必须手动补。  
> 为了降低首次学习复杂度，建议 Lab02 优先用控制台创建；CLI 版本作为参考放在第 11 节。

---

## 7. 第一次执行：手动触发并观察完整链路

### 7.1 手动启动第一次执行

```bash
aws codepipeline start-pipeline-execution \
  --region $REGION \
  --name $PIPELINE_NAME
```

等待执行完成：

```bash
for i in $(seq 1 60); do
  STATUS=$(aws codepipeline get-pipeline-state \
    --region $REGION \
    --name $PIPELINE_NAME \
    --query "stageStates[?stageName=='Deploy'].actionStates[0].latestExecution.status" \
    --output text)

  echo "Deploy status: $STATUS"
  [ "$STATUS" = "Succeeded" ] && break
  sleep 10
done
```

查看各 Stage 状态：

```bash
aws codepipeline get-pipeline-state \
  --region $REGION \
  --name $PIPELINE_NAME \
  --query 'stageStates[].{Stage:stageName,Status:latestExecution.status,ActionStatus:actionStates[].latestExecution.status}' \
  --output table
```

预期：

| Stage | 状态 |
|---|---|
| Source | Succeeded |
| Build | Succeeded |
| Deploy | Succeeded |

### 7.2 关键观察：Artifact 存储路径

```bash
# 查看 artifact store 里的目录结构
aws s3 ls s3://$ART_BUCKET --recursive --region $REGION | head -30
```

预期看到类似：

```text
dop01-pipeline/SourceArtifact/<execution-id-1>/source.zip
dop01-pipeline/BuildArtifact/<execution-id-1>/build-output.zip
```

**重点**：

- 每个 `PipelineExecutionId` 对应一个独立目录。
- `SourceArtifact` 和 `BuildArtifact` 按 artifact 名称分层。
- 这与 Lab01 的 `s3://art-bucket/build-output.zip` 单文件覆盖完全不同。

### 7.3 关键观察：Deploy 目标保留历史

```bash
aws s3 ls s3://$DEP_BUCKET/build/ --region $REGION
```

预期看到：

```text
build/<execution-id-1>/
  build-output.zip
```

因为 Deploy 的 `ObjectKey` 使用了：

```text
build/#{codepipeline.PipelineExecutionId}/build-output.zip
```

`#{codepipeline.PipelineExecutionId}` 是 CodePipeline 的**预留命名空间变量**，每次执行自动可用[reference:2]。

---

## 8. 第二次执行：验证事件驱动触发

### 8.1 修改代码并上传，不手动 start

```bash
cd /tmp/$P-src

cat > app.py <<'EOF'
def add(a, b):
    return a + b

def multiply(a, b):
    return a * b
EOF

rm -f source.zip
zip -r source.zip app.py test_app.py requirements.txt buildspec.yml

cd ~/workspaces/ssa

aws s3 cp /tmp/$P-src/source.zip s3://$SRC_BUCKET/source.zip --region $REGION
```

等待 30–60 秒后查执行列表：

```bash
aws codepipeline list-pipeline-executions \
  --region $REGION \
  --pipeline-name $PIPELINE_NAME \
  --max-items 3 \
  --query 'pipelineExecutionSummaries[].{Id:pipelineExecutionId,Status:status,Trigger:trigger.triggerType,Detail:trigger.triggerDetail}' \
  --output table
```

预期：

- 出现新的 execution。
- `Trigger` 是 `CloudWatchEvent` / EventBridge 类事件，**不是** `StartPipelineExecution`。

### 8.2 观察 S3 Source 版本控制的作用

```bash
aws s3api list-object-versions \
  --bucket $SRC_BUCKET \
  --prefix source.zip \
  --region $REGION \
  --query 'Versions[].{VersionId:VersionId,LastModified:LastModified,IsLatest:IsLatest}' \
  --output table
```

你会看到：

- 每次上传 `source.zip` 都产生一个新的 **VersionId**。
- S3 Source Action 依赖这个版本变化来触发流水线。
- 如果 Source 桶**没有开启版本控制**，S3 Source Action 无法正常工作。

> 这是 Lab01 里“version 概念不强”的根源修复：**Lab02 的自动触发直接依赖 S3 versioning。**

### 8.3 观察第二次执行的 artifact 路径

```bash
aws s3 ls s3://$ART_BUCKET --recursive --region $REGION | head -30
aws s3 ls s3://$DEP_BUCKET/build/ --region $REGION
```

预期：

- Artifact store 中出现**第二个 execution 目录**。
- Deploy 桶中出现 `build/<execution-id-2>/build-output.zip`。
- 两次执行的构件**互相隔离**，不会覆盖。

---

## 9. 第三次执行：Build 失败，下游阻断

### 9.1 改坏代码并上传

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

等待触发后查看：

```bash
aws codepipeline get-pipeline-state \
  --region $REGION \
  --name $PIPELINE_NAME \
  --query 'stageStates[].{Stage:stageName,Status:latestExecution.status,ActionStatus:actionStates[].latestExecution.status}' \
  --output table
```

预期：

- Build 阶段 `Failed`
- Deploy 不执行

查看 CodeBuild 日志：

```bash
aws logs tail "/aws/codebuild/$PROJECT_NAME" \
  --region $REGION \
  --since 10m
```

预期看到 `pytest` 断言失败。

### 9.2 观察 artifact store 是否产生新的 BuildArtifact

```bash
aws s3 ls s3://$ART_BUCKET --recursive --region $REGION | grep "$(aws codepipeline list-pipeline-executions --region $REGION --pipeline-name $PIPELINE_NAME --query 'pipelineExecutionSummaries[0].pipelineExecutionId' --output text)"
```

预期：失败执行的目录下，`SourceArtifact` 存在，但 `BuildArtifact` **不存在或为空**（因为 Build 失败，没有产出 BuildOutput）。

> 这就是“构件隔离”的价值：失败执行的残缺构件不会污染历史成功执行的构件。

---

## 10. 观察细节与考点映射

```bash
# 查看流水线定义
aws codepipeline get-pipeline \
  --region $REGION \
  --name $PIPELINE_NAME

# 查看某个 execution 的 artifact 位置
aws codepipeline list-action-executions \
  --region $REGION \
  --pipeline-name $PIPELINE_NAME \
  --query 'actionExecutionDetails[].{Action:actionName,Status:status,Outputs:output.executionResult.externalExecutionId}' \
  --output table
```

| 考点 | 本 Lab 观察点 |
|---|---|
| Stage / Action 编排 | Source → Build → Deploy 顺序执行 |
| Artifact 传递 | `SourceOutput → Build`，`BuildOutput → Deploy` |
| Artifact 隔离 | `s3://art-bucket/<pipeline>/<artifact>/<executionId>/` |
| CodePipeline 变量 | `#{codepipeline.PipelineExecutionId}` 用于 Deploy ObjectKey |
| S3 Source 版本控制 | Source 桶必须开 Versioning，否则不触发 |
| 事件驱动触发 | S3 ObjectCreated → EventBridge → StartPipelineExecution |
| 两个独立角色 | CodePipeline role ≠ CodeBuild role |
| 失败传播 | Build Failed → Deploy 不执行 |
| CodeBuild Source 类型 | 流水线场景必须 `CODEPIPELINE` |

---

## 11. CLI 创建流水线参考（可选）

如果你坚持用 CLI 创建，以下是完整 JSON 和 EventBridge 补充步骤。

### 11.1 流水线 JSON

```bash
cat > /tmp/$P-pipeline.json <<EOF
{
  "pipeline": {
    "name": "$PIPELINE_NAME",
    "roleArn": "$CP_ROLE_ARN",
    "artifactStore": {
      "type": "S3",
      "location": "$ART_BUCKET"
    },
    "stages": [
      {
        "name": "Source",
        "actions": [
          {
            "name": "S3Source",
            "actionTypeId": {
              "category": "Source",
              "owner": "AWS",
              "provider": "S3",
              "version": "1"
            },
            "configuration": {
              "S3Bucket": "$SRC_BUCKET",
              "S3ObjectKey": "source.zip",
              "PollForSourceChanges": "false"
            },
            "outputArtifacts": [{"name": "SourceOutput"}],
            "runOrder": 1
          }
        ]
      },
      {
        "name": "Build",
        "actions": [
          {
            "name": "UnitTest",
            "actionTypeId": {
              "category": "Build",
              "owner": "AWS",
              "provider": "CodeBuild",
              "version": "1"
            },
            "configuration": {"ProjectName": "$PROJECT_NAME"},
            "inputArtifacts": [{"name": "SourceOutput"}],
            "outputArtifacts": [{"name": "BuildOutput"}],
            "runOrder": 1
          }
        ]
      },
      {
        "name": "Deploy",
        "actions": [
          {
            "name": "PublishArtifact",
            "actionTypeId": {
              "category": "Deploy",
              "owner": "AWS",
              "provider": "S3",
              "version": "1"
            },
            "configuration": {
              "BucketName": "$DEP_BUCKET",
              "ObjectKey": "build/#{codepipeline.PipelineExecutionId}/build-output.zip",
              "Extract": "false"
            },
            "inputArtifacts": [{"name": "BuildOutput"}],
            "runOrder": 1
          }
        ]
      }
    ]
  }
}
EOF

aws codepipeline create-pipeline \
  --region $REGION \
  --cli-input-json file:///tmp/$P-pipeline.json
```

### 11.2 EventBridge 规则（CLI 创建后必须补）

```bash
cat > /tmp/$P-event-pattern.json <<EOF
{
  "source": ["aws.s3"],
  "detail-type": ["Object Created"],
  "detail": {
    "bucket": {"name": ["$SRC_BUCKET"]},
    "object": {"key": ["source.zip"]}
  }
}
EOF

aws events put-rule \
  --region $REGION \
  --name $P-s3-source-rule \
  --event-pattern file:///tmp/$P-event-pattern.json

# 需要 EventBridge 调 CodePipeline 的角色
cat > /tmp/$P-events-trust.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {"Service": "events.amazonaws.com"},
      "Action": "sts:AssumeRole"
    }
  ]
}
EOF

aws iam create-role \
  --role-name $P-events-role \
  --assume-role-policy-document file:///tmp/$P-events-trust.json || true

cat > /tmp/$P-events-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "codepipeline:StartPipelineExecution",
      "Resource": "arn:aws:codepipeline:$REGION:$ACCOUNT_ID:$PIPELINE_NAME"
    }
  ]
}
EOF

aws iam put-role-policy \
  --role-name $P-events-role \
  --policy-name $P-events-policy \
  --policy-document file:///tmp/$P-events-policy.json

EVENTS_ROLE_ARN=arn:aws:iam::$ACCOUNT_ID:role/$P-events-role

aws events put-targets \
  --region $REGION \
  --rule $P-s3-source-rule \
  --targets "[{\"Id\":\"1\",\"Arn\":\"arn:aws:codepipeline:$REGION:$ACCOUNT_ID:$PIPELINE_NAME\",\"RoleArn\":\"$EVENTS_ROLE_ARN\"}]"
```

---

## 12. 常见故障排查

| 现象 | 可能原因 | 修复 |
|---|---|---|
| 上传 `source.zip` 后流水线不触发 | Source 桶未开 Versioning | 开启 Versioning |
| 上传后不触发 | CLI 创建流水线但没建 EventBridge 规则 | 执行 11.2 |
| Build 报找不到 buildspec | CodeBuild 项目 Source 不是 `CODEPIPELINE` | 用 CLI 创建或由流水线自动创建 |
| Deploy 报 artifact 找不到 | CodeBuild artifacts type 不是 `CODEPIPELINE` | 改为 `--artifacts type=CODEPIPELINE` |
| Deploy 的 ObjectKey 变量没解析 | 变量语法写错 | 确认是 `#{codepipeline.PipelineExecutionId}`，不是 `${...}` |
| 清理桶报 `BucketNotEmpty` | Source 桶开了版本控制 | 删除所有 Versions 和 DeleteMarkers |
| 控制台 Create build project 找不到 CodePipeline 源 | 正常现象 | 在流水线里创建，或用 CLI |

---

## 13. 清理脚本

保存为 `cleanup-lab2.sh`：

```bash
#!/usr/bin/env bash
# DOP Lab02 cleanup
set -uo pipefail

REGION="${REGION:-us-east-1}"
P="${P:-dop01}"
ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"

SRC_BUCKET="${SRC_BUCKET:-$P-src-$ACCOUNT_ID}"
ART_BUCKET="${ART_BUCKET:-$P-artifacts-$ACCOUNT_ID}"
DEP_BUCKET="${DEP_BUCKET:-$P-deploy-$ACCOUNT_ID}"

PROJECT_NAME="${PROJECT_NAME:-$P-build}"
PIPELINE_NAME="${PIPELINE_NAME:-$P-pipeline}"

CB_ROLE_NAME="${CB_ROLE_NAME:-$P-codebuild-role}"
CP_ROLE_NAME="${CP_ROLE_NAME:-$P-codepipeline-role}"
EVENTS_ROLE_NAME="${EVENTS_ROLE_NAME:-$P-events-role}"

log() { echo "[cleanup-lab2] $*"; }

# 1. 删流水线
log "1/6 Delete pipeline"
aws codepipeline delete-pipeline --region "$REGION" --name "$PIPELINE_NAME" >/dev/null 2>&1 || true

# 2. 删 EventBridge 规则和目标
log "2/6 Delete EventBridge rules"
for rule in $(aws events list-rules --region "$REGION" \
  --query "Rules[?contains(Name, '$P')].Name" --output text 2>/dev/null || true); do
  for id in $(aws events list-targets-by-rule --region "$REGION" --rule "$rule" \
    --query 'Targets[].Id' --output text 2>/dev/null || true); do
    aws events remove-targets --region "$REGION" --rule "$rule" --ids "$id" >/dev/null 2>&1 || true
  done
  aws events delete-rule --region "$REGION" --name "$rule" >/dev/null 2>&1 || true
done

# 3. 删 CodeBuild 项目
log "3/6 Delete CodeBuild project"
aws codebuild delete-project --region "$REGION" --name "$PROJECT_NAME" >/dev/null 2>&1 || true
aws logs delete-log-group --region "$REGION" --log-group-name "/aws/codebuild/$PROJECT_NAME" >/dev/null 2>&1 || true

# 4. 删三个 S3 桶（含版本化 Source 桶）
empty_and_delete_bucket() {
  local bucket="$1"
  if ! aws s3api head-bucket --bucket "$bucket" --region "$REGION" >/dev/null 2>&1; then
    log "  bucket not found: $bucket"
    return 0
  fi
  log "  emptying bucket: $bucket"

  while IFS=$'\t' read -r key vid; do
    [ -z "${key:-}" ] && continue
    aws s3api delete-object --bucket "$bucket" --key "$key" --version-id "$vid" --region "$REGION" >/dev/null 2>&1 || true
  done < <(aws s3api list-object-versions --bucket "$bucket" --region "$REGION" \
    --query 'Versions[].[Key,VersionId]' --output text 2>/dev/null || true)

  while IFS=$'\t' read -r key vid; do
    [ -z "${key:-}" ] && continue
    aws s3api delete-object --bucket "$bucket" --key "$key" --version-id "$vid" --region "$REGION" >/dev/null 2>&1 || true
  done < <(aws s3api list-object-versions --bucket "$bucket" --region "$REGION" \
    --query 'DeleteMarkers[].[Key,VersionId]' --output text 2>/dev/null || true)

  aws s3 rm "s3://$bucket" --recursive --region "$REGION" >/dev/null 2>&1 || true
  aws s3 rb "s3://$bucket" --region "$REGION" >/dev/null 2>&1 || log "  failed to delete bucket: $bucket"
}

log "4/6 Delete S3 buckets"
empty_and_delete_bucket "$SRC_BUCKET"
empty_and_delete_bucket "$ART_BUCKET"
empty_and_delete_bucket "$DEP_BUCKET"

# 5. 删 IAM 角色
detach_and_delete_role() {
  local role="$1"
  if ! aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    log "  role not found: $role"
    return 0
  fi
  log "  deleting role: $role"

  for arn in $(aws iam list-attached-role-policies --role-name "$role" \
    --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null || true); do
    aws iam detach-role-policy --role-name "$role" --policy-arn "$arn" >/dev/null 2>&1 || true
  done

  for name in $(aws iam list-role-policies --role-name "$role" \
    --query 'PolicyNames[]' --output text 2>/dev/null || true); do
    aws iam delete-role-policy --role-name "$role" --policy-name "$name" >/dev/null 2>&1 || true
  done

  aws iam delete-role --role-name "$role" >/dev/null 2>&1 || log "  failed to delete role: $role"
}

log "5/6 Delete IAM roles"
detach_and_delete_role "$CP_ROLE_NAME"
detach_and_delete_role "$CB_ROLE_NAME"
detach_and_delete_role "$EVENTS_ROLE_NAME"

# 6. 本地临时文件
log "6/6 Clean local temp files"
rm -rf "/tmp/$P-src" 2>/dev/null || true
rm -f /tmp/$P-*.json 2>/dev/null || true

log "Done."
```

执行：

```bash
chmod +x cleanup-lab2.sh
./cleanup-lab2.sh
```

---

## 14. 完成标准

你能亲眼确认并解释以下 6 点：

1. 上传 `source.zip` 后流水线自动触发，Trigger 是 EventBridge/CloudWatchEvent，不是手动 Start。
2. Artifact store 中出现 `dop01-pipeline/<artifact-name>/<executionId>/` 的多级目录，**每次执行独立隔离**。
3. Deploy 桶中出现 `build/<execution-id>/build-output.zip`，使用 `#{codepipeline.PipelineExecutionId}` 保留了历史版本。
4. Source 桶必须开启 Versioning，S3 Source Action 依赖版本变化检测变更。
5. Build 失败时，Deploy 不执行，且失败执行的 artifact 目录下没有 `BuildOutput`。
6. CodePipeline role 和 CodeBuild role 是两个独立角色，各自信任不同服务。

---

## 15. 一句话总结

Lab02 的核心不是“再跑一遍构建”，而是**看到 CodePipeline 的构件版本模型**：每次执行一个 `PipelineExecutionId`，artifact 按执行隔离，Deploy 用变量保留历史，自动触发依赖 S3 Versioning + EventBridge。  
跑通 Lab02 后，Lab03 再在 Build 和 Deploy 之间插入 Manual Approval，验证门禁阻断。