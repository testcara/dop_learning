# DOP Lab06：AWS CDK 入门（用 Python 重建最小流水线）

> 目标：在 Lab05 手工 CloudFormation 的基础上，用 Python CDK 重建同一条最小流水线，理解：  
> - CDK App / Stack / Construct 三层结构  
> - L2 Construct 如何自动补齐 IAM、Bucket Policy、EventBridge 规则  
> - `cdk bootstrap` 在账号/区域里创建了什么  
> - `cdk synth` 生成的 CloudFormation 模板是什么样  
> - `cdk diff` / `cdk deploy` 底层仍走 CloudFormation Change Set  
> - `cdk destroy` 与 `auto_delete_objects` 的关系  
> 区域：`us-east-1`  
> 语言：Python  
> 前缀：`dop06`  
> 说明：本 Lab 使用 `RemovalPolicy.DESTROY` + `auto_delete_objects=True` 方便清理；生产环境通常应避免自动删桶。

---

## 0. 先记住这张关系图

```text
Python CDK 代码 (app.py + stack.py)
        │
        │  cdk synth
        ▼
cdk.out/CdkDemoStack.template.json   ← 本质就是 CloudFormation 模板
        │
        │  cdk deploy（底层调用 CloudFormation Change Set）
        ▼
CloudFormation Stack: CdkDemoStack
        │
        ├── 创建 S3 / IAM / CodeBuild / CodePipeline / EventBridge
        ├── 更新走 Change Set
        ├── 失败走 CloudFormation 回滚
        └── 漂移检测仍由 CloudFormation 负责
```

关键结论：

- **CDK 是开发时框架，不是运行时服务。**
- **部署引擎仍然是 CloudFormation。**
- **CDK L2 不是魔法，它会自动生成 IAM Role、Policy、EventBridge Rule 等一堆 CFN 资源。**
- **`cdk bootstrap` 会创建一个名为 `CDKToolkit` 的 CloudFormation Stack。**

---

## 1. 前置检查与安装

需要本机有 Node.js（为了 CDK CLI）和 Python 环境。

```bash
node -v
npm -v
python3 --version

# 安装 AWS CDK CLI
npm install -g aws-cdk

# 验证
cdk --version
```

如果 `npm install -g` 权限不足，可以用：

```bash
npx aws-cdk --version
```

后面命令里的 `cdk` 可替换为 `npx aws-cdk`。

设置变量：

```bash
export REGION=us-east-1
export P=dop06
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

echo "ACCOUNT_ID=$ACCOUNT_ID"
echo "REGION=$REGION"
echo "P=$P"
```

确认 AWS CLI 有权限：

```bash
aws sts get-caller-identity
```

---

## 2. 初始化 CDK Python 项目

单独建一个目录，避免和前面的 Shell 实验混在一起。

```bash
rm -rf ~/workspaces/cdk-demo
mkdir -p ~/workspaces/cdk-demo
cd ~/workspaces/cdk-demo

cdk init app --language python
ls -la
```

初始化后你会看到：

```text
app.py
cdk.json
requirements.txt
cdk_demo/
  ├── __init__.py
  └── cdk_demo_stack.py
tests/
```

激活 CDK 自己创建的虚拟环境并安装依赖：

```bash
source .venv/bin/activate
pip install -r requirements.txt
```

先做一次空栈 synth，确认工具链正常：

```bash
cdk synth
```

此时输出的是一个几乎空的 CloudFormation 模板。说明 `cdk synth` 工作正常。

---

## 3. 编写最小流水线 Stack

### 3.1 修改 `cdk_demo/cdk_demo_stack.py`

把文件内容替换为：

```python
from aws_cdk import (
    # Duration,
    CfnOutput,
    Stack,
    RemovalPolicy,
    aws_s3 as s3,
    aws_codebuild as codebuild,
    aws_codepipeline as codepipeline,
    aws_codepipeline_actions as cpactions,
    aws_cloudtrail as cloudtrail,
)
from constructs import Construct

class CdkDemoStack(Stack):

    def __init__(self, scope: Construct, construct_id: str, prefix: str, **kwargs) -> None:
        super().__init__(scope, construct_id, **kwargs)

        # 1. source bucket:  open versioning and forbid public access
        src_bucket = s3.Bucket(
            self, "SourceBucket",
            bucket_name=f"{prefix}-src-{self.account}",
            versioned=True,
            block_public_access=s3.BlockPublicAccess.BLOCK_ALL,
            removal_policy=RemovalPolicy.DESTROY,
            auto_delete_objects=True,
        )
        # 创建 CloudTrail Trail，并让它捕获源桶的写入事件
        trail = cloudtrail.Trail(self, "SourceBucketTrail")
        trail.add_s3_event_selector(
            [
                cloudtrail.S3EventSelector(
                bucket=src_bucket,
                object_prefix="source.zip",  # 可选，精确匹配对象键
            )
        ],
        read_write_type=cloudtrail.ReadWriteType.WRITE_ONLY,
)
        # 2. Artifact Bucket
        artifacts_bucket = s3.Bucket(
            self, "ArtifactsBucket",
            bucket_name=f"{prefix}-artifacts-{self.account}",
            block_public_access=s3.BlockPublicAccess.BLOCK_ALL,
            removal_policy=RemovalPolicy.DESTROY,
            auto_delete_objects=True,
        )

        # 3. Deploy Bucket
        deploy_bucket = s3.Bucket(
            self, "DeployBucket",
            bucket_name=f"{prefix}-deploy-{self.account}",
            block_public_access=s3.BlockPublicAccess.BLOCK_ALL,
            removal_policy=RemovalPolicy.DESTROY,
            auto_delete_objects=True,
        )

        # 4. CodeBuild
        build_project = codebuild.PipelineProject(
            self, "BuildProject",
            project_name=f"{prefix}-build",
            environment=codebuild.BuildEnvironment(
                build_image=codebuild.LinuxBuildImage.STANDARD_7_0,
                compute_type=codebuild.ComputeType.SMALL,
            ),
            build_spec=codebuild.BuildSpec.from_source_filename("buildspec.yml"),
        )

        # 5. CodeBuild artifacts
        source_output=codepipeline.Artifact("SourceArtifact")
        build_output=codepipeline.Artifact("BuildArtifact")

        # 6. CodePipeline
        pipeline = codepipeline.Pipeline(
            self, "Pipeline",
            pipeline_name=f"{prefix}-pipeline",
            artifact_bucket=artifacts_bucket,
            stages=[
                codepipeline.StageProps(
                    stage_name="Source",
                    actions=[
                        cpactions.S3SourceAction(
                            action_name="S3Source",
                            bucket=src_bucket,
                            bucket_key="source.zip",
                            output=source_output,
                            trigger=cpactions.S3Trigger.EVENTS,
                        )
                    ],
                ),
                codepipeline.StageProps(
                    stage_name="Build",
                    actions=[
                        cpactions.CodeBuildAction(
                            action_name="UnitTest",
                            project=build_project,
                            input=source_output,
                            outputs=[build_output],
                        )
                    ],
                ),
                codepipeline.StageProps(
                    stage_name="Deploy",
                    actions=[
                        cpactions.S3DeployAction(
                            action_name="PublishArtifact",
                            bucket=deploy_bucket,
                            input=build_output,
                            object_key="build/#{codepipeline.PipelineExecutionId}/build-output.zip",
                            extract=False,
                        )
                    ],
                ),
            ],
        )

        # 7. output key info
        CfnOutput(self, "PipelineName", value=pipeline.pipeline_name)
        CfnOutput(self, "SourceBucketName", value=src_bucket.bucket_name)
        CfnOutput(self, "ArtifactsBucketName", value=artifacts_bucket.bucket_name)
        CfnOutput(self, "DeployBucketName", value=deploy_bucket.bucket_name)
        CfnOutput(self, "BuildProjectName", value=build_project.project_name)
```

### 3.2 修改 `app.py`

把文件内容替换为：

```python
#!/usr/bin/env python3
import os
import aws_cdk as cdk

from cdk_demo.cdk_demo_stack import CdkDemoStack

app = cdk.App()

prefix = app.node.try_get_context("prefix") or "dop06"

CdkDemoStack(
    app,
    "CdkDemoStack",
    prefix=prefix,
    env=cdk.Environment(
        account=os.getenv("CDK_DEFAULT_ACCOUNT"),
        region=os.getenv("CDK_DEFAULT_REGION", "us-east-1"),
    ),
)

app.synth()
```

设置 CDK 默认环境变量：

```bash
export CDK_DEFAULT_ACCOUNT=$ACCOUNT_ID
export CDK_DEFAULT_REGION=$REGION
```

---

## 4. `cdk bootstrap`：解释并在账号/区域初始化 CDK 工具链

首次在某个账号 + 区域使用 CDK 时，需要 bootstrap：

```bash
cdk bootstrap aws://$ACCOUNT_ID/$REGION
```

它会创建一个名为 `CDKToolkit` 的 CloudFormation Stack，里面通常包含：

- 一个 CDK staging S3 bucket（用于上传模板和资源）
- 一个 ECR 仓库（用于容器资源）
- 若干 CDK 执行角色和默认策略

验证：

```bash
aws cloudformation describe-stacks \
  --region $REGION \
  --stack-name CDKToolkit \
  --query 'Stacks[0].StackStatus' \
  --output text
```

预期：

```text
CREATE_COMPLETE
```

> DOP 考点：CDK 部署不是“绕过 CloudFormation”，而是依赖 bootstrap 创建的 staging 资源和角色，再由 CloudFormation 执行变更。

---

## 5. `cdk synth`：查看生成的 CloudFormation 模板

```bash
cdk synth
```

观察输出或生成的文件：

```bash
ls -la cdk.out/
```

你会看到类似：

```text
cdk.out/
  ├── CdkDemoStack.template.json
  ├── manifest.json
  └── ...
```

查看模板中的关键资源：

```bash
python3 - <<'PY'
import json, glob

files = glob.glob("cdk.out/*.template.json")
print("Template files:", files)

with open(files[0]) as f:
    tpl = json.load(f)

resources = tpl.get("Resources", {})
print("Resource count:", len(resources))
for logical_id, res in resources.items():
    print(f"{logical_id:40s} {res.get('Type')}")
PY
```

你会看到类似：

```text
SourceBucket                             AWS::S3::Bucket
ArtifactsBucket                          AWS::S3::Bucket
DeployBucket                             AWS::S3::Bucket
BuildProjectRole...                      AWS::IAM::Role
BuildProject...                          AWS::CodeBuild::Project
PipelineRole...                          AWS::IAM::Role
Pipeline...                              AWS::CodePipeline::Pipeline
PipelineEventsRole...                    AWS::IAM::Role
SourceBucketEventsRule...                AWS::Events::Rule
Custom::S3AutoDeleteObjects...           AWS::CloudFormation::CustomResource
```

重点观察：

1. **IAM Role、Policy 全是 CDK 自动生成的**，不需要手写。
2. **`S3SourceAction(trigger=S3Trigger.EVENTS)` 自动生成了 EventBridge Rule 和对应 Role**，不需要像 Lab02 那样手动补。
3. **`auto_delete_objects=True` 生成了一个 Custom Resource（Lambda）**，用于删栈时清空桶。生产要谨慎，因为这会自动删数据。
4. 没有生成 `CDKToolkit` 模板，那是 bootstrap 阶段单独生成的。

---

## 6. `cdk diff` 与 `cdk deploy`

### 6.1 先 diff 看变更

```bash
cdk diff
```

首次部署会显示大量 `+` 资源。

### 6.2 部署

```bash
cdk deploy --require-approval broadening
```

`--require-approval broadening` 会在涉及 IAM 或安全组放宽时要求确认。教学时也可以直接：

```bash
cdk deploy
```

部署完成后会输出 Stack Outputs，例如：

```text
CdkDemoStack.PipelineName = dop06-pipeline
CdkDemoStack.SourceBucketName = dop06-src-<account>
CdkDemoStack.ArtifactsBucketName = dop06-artifacts-<account>
CdkDemoStack.DeployBucketName = dop06-deploy-<account>
CdkDemoStack.BuildProjectName = dop06-build
```

验证：

```bash
aws cloudformation describe-stacks \
  --region $REGION \
  --stack-name CdkDemoStack \
  --query 'Stacks[0].{Status:StackStatus,Outputs:Outputs}' \
  --output json
```

查看 CodePipeline：

```bash
aws codepipeline get-pipeline \
  --region $REGION \
  --name dop06-pipeline \
  --query 'pipeline.stages[].name' \
  --output text
```

预期：

```text
Source  Build  Deploy
```

---

## 7. 准备源码并上传，验证自动触发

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

cd ~/workspaces/cdk-demo

SRC_BUCKET=$P-src-$ACCOUNT_ID
DEP_BUCKET=$P-deploy-$ACCOUNT_ID

aws s3 cp /tmp/$P-src/source.zip s3://$SRC_BUCKET/source.zip --region $REGION
```

等 30–60 秒后查看执行：

```bash
aws codepipeline list-pipeline-executions \
  --region $REGION \
  --pipeline-name $P-pipeline \
  --max-items 3 \
  --query 'pipelineExecutionSummaries[].{Id:pipelineExecutionId,Status:status,Trigger:trigger.triggerType}' \
  --output table
```

等待 Deploy 成功：

```bash
for i in $(seq 1 60); do
  STATUS=$(aws codepipeline get-pipeline-state \
    --region $REGION \
    --name $P-pipeline \
    --query "stageStates[?stageName=='Deploy'].actionStates[0].latestExecution.status" \
    --output text)
  echo "Deploy status: $STATUS"
  [ "$STATUS" = "Succeeded" ] && break
  sleep 10
done

aws s3 ls s3://$DEP_BUCKET/build/ --region $REGION
```

预期看到 `build/<executionId>/build-output.zip`。

---

## 8. 修改 CDK 代码，体验 `cdk diff` 和更新

### 8.1 在 CodeBuild 环境里加一个环境变量

编辑 `cdk_demo/cdk_demo_stack.py`，在 `build_project` 的 `environment` 里加：

```python
            environment=codebuild.BuildEnvironment(
                build_image=codebuild.LinuxBuildImage.STANDARD_7_0,
                compute_type=codebuild.ComputeType.SMALL,
                environment_variables={
                    "APP_ENV": codebuild.BuildEnvironmentVariable(
                        value="cdk-v2",
                        type=codebuild.BuildEnvironmentVariableType.PLAINTEXT,
                    )
                },
            ),
```

### 8.2 `cdk diff`

```bash
cdk diff
```

预期看到：

```text
Resources
[~] AWS::CodeBuild::Project ... 
 └─ [+] Environment.EnvironmentVariables
```

这说明 CDK 会生成 Change Set，而不是直接覆盖。

### 8.3 `cdk deploy`

```bash
cdk deploy
```

验证环境变量：

```bash
aws codebuild batch-get-projects \
  --region $REGION \
  --names dop06-build \
  --query 'projects[0].environment.environmentVariables' \
  --output table
```

预期：

```text
APP_ENV  cdk-v2
```

---

## 9. 观察 L2 自动生成的关键权限

```bash
# 查看 CodePipeline 生成的角色
PIPE_ROLE=$(aws codepipeline get-pipeline \
  --region $REGION \
  --name dop06-pipeline \
  --query 'pipeline.roleArn' \
  --output text)

echo "Pipeline role: $PIPE_ROLE"
```

```bash
# 查看该角色附加的内联策略
ROLE_NAME=$(echo "$PIPE_ROLE" | awk -F/ '{print $NF}')
aws iam list-role-policies \
  --role-name "$ROLE_NAME" \
  --output table
```

```bash
# 查看 CodeBuild 项目角色
aws codebuild batch-get-projects \
  --region $REGION \
  --names dop06-build \
  --query 'projects[0].serviceRole' \
  --output text
```

重点理解：

- 在 Lab02–Lab05 中，这些角色、权限、EventBridge 规则都要你手工补。
- 在 CDK 中，`S3SourceAction`、`CodeBuildAction`、`S3DeployAction` 会自动给 Pipeline Role 和 Project Role 添加对应权限。
- `S3Trigger.EVENTS` 会自动生成 EventBridge 规则，不需要手动 `put-rule` / `put-targets`。

---

## 10. 漂移检测与回滚：仍然是 CloudFormation

### 10.1 手工制造漂移

改 CodeBuild 项目的描述：

```bash
aws codebuild update-project \
  --region $REGION \
  --name dop06-build \
  --description "manual drift"

aws codebuild batch-get-projects \
  --region $REGION \
  --names dop06-build \
  --query 'projects[0].description' \
  --output text
```

### 10.2 启动 CloudFormation 漂移检测

```bash
DRIFT_ID=$(aws cloudformation detect-stack-drift \
  --region $REGION \
  --stack-name CdkDemoStack \
  --query 'StackDriftDetectionId' \
  --output text)

for i in $(seq 1 30); do
  STATUS=$(aws cloudformation describe-stack-drift-detection-status \
    --region $REGION \
    --stack-drift-detection-id "$DRIFT_ID" \
    --query 'DetectionStatus' \
    --output text)
  echo "DetectionStatus: $STATUS"
  [ "$STATUS" = "DETECTION_COMPLETE" ] && break
  sleep 5
done

aws cloudformation describe-stack-resource-drifts \
  --region $REGION \
  --stack-name CdkDemoStack \
  --stack-resource-drift-status-filters MODIFIED \
  --query 'StackResourceDrifts[].{LogicalId:LogicalResourceId,Type:ResourceType,Status:StackResourceDriftStatus,Diff:PropertyDifferences}' \
  --output json
```

预期看到 `BuildProject` 的 `Description` 被标记为 `MODIFIED`。

### 10.3 用 `cdk deploy` 修复漂移

```bash
cdk diff
cdk deploy
```

`cdk diff` 会显示 CloudFormation 需要把描述改回代码里的值；`cdk deploy` 执行 Change Set 后恢复一致。

> 这再次证明：CDK 改的仍然是 CloudFormation 模板，漂移检测和修复走的还是 CloudFormation 机制。

---

## 11. 清理：`cdk destroy`

因为我们在 Stack 里设置了：

```python
removal_policy=RemovalPolicy.DESTROY,
auto_delete_objects=True,
```

所以 `cdk destroy` 会通过自定义资源 Lambda 自动清空版本化桶，再删桶。

```bash
cdk destroy
```

会提示确认：

```text
Are you sure you want to delete: CdkDemoStack (y/n)
```

输入 `y`。

验证：

```bash
aws cloudformation describe-stacks \
  --region $REGION \
  --stack-name CdkDemoStack \
  --query 'Stacks[0].StackStatus' \
  --output text 2>/dev/null || echo "stack deleted"

aws s3 ls s3://$P-src-$ACCOUNT_ID --region $REGION 2>/dev/null || echo "src bucket deleted"
aws s3 ls s3://$P-artifacts-$ACCOUNT_ID --region $REGION 2>/dev/null || echo "artifacts bucket deleted"
aws s3 ls s3://$P-deploy-$ACCOUNT_ID --region $REGION 2>/dev/null || echo "deploy bucket deleted"
```

如果栈删除了但某个桶残留（例如自定义资源失败），手动清理：

```bash
for b in $P-src-$ACCOUNT_ID $P-artifacts-$ACCOUNT_ID $P-deploy-$ACCOUNT_ID; do
  aws s3 rm "s3://$b" --recursive --region $REGION 2>/dev/null || true
  aws s3 rb "s3://$b" --region $REGION 2>/dev/null || true
done
```

> 清理 `CDKToolkit`（可选，不建议随便删，因为其他 CDK 项目也会用）：
>
> ```bash
> # 仅在你确定不再用 CDK 时执行
> # aws cloudformation delete-stack --region $REGION --stack-name CDKToolkit
> ```

---

## 12. 常见故障排查

| 现象 | 可能原因 | 修复 |
|---|---|---|
| `cdk: command not found` | 未安装 CDK CLI 或 npm 全局路径不在 PATH | 用 `npx aws-cdk`，或检查 npm prefix |
| `cdk bootstrap` 报权限不足 | 当前凭证不能创建 IAM Role / S3 | 换管理员凭证或补权限 |
| `cdk deploy` 报桶名已存在 | 之前未清理旧桶 | 删旧桶或改 `prefix` |
| `cdk deploy` 报 `Environment` 缺失 | 未设置 `CDK_DEFAULT_ACCOUNT` / `CDK_DEFAULT_REGION` | 先 export，再 `cdk deploy` |
| 流水线不自动触发 | 没传 `source.zip`，或 key 不是 `source.zip` | 检查 `bucket_key` 和上传路径 |
| Build 报找不到 buildspec | zip 根目录没有 `buildspec.yml` | 重新打包 |
| `cdk destroy` 卡住 | 桶里对象太多或自定义资源超时 | 手动清空桶后重试 |
| `cdk diff` 没有变化 | 代码没改，或改了但未保存 | 检查文件 |

---

## 13. DOP 考点映射

| 考点 | 本 Lab 观察点 |
|---|---|
| CDK 与 CloudFormation 关系 | `cdk synth` 生成 CFN 模板，`cdk deploy` 调 CFN |
| CDK App / Stack / Construct | `app.py` 定义 App，`CdkDemoStack` 继承 Stack，L2 Construct 组装资源 |
| L1 / L2 / L3 | 本 Lab 用 L2：`s3.Bucket`、`codebuild.Project`、`codepipeline.Pipeline` |
| `cdk bootstrap` | 创建 `CDKToolkit` Stack（staging bucket、ECR、角色） |
| `cdk synth` | 生成 `cdk.out/*.template.json` |
| `cdk diff` | 相当于查看 Change Set 差异 |
| 自动权限生成 | Pipeline Role / Project Role / EventBridge Role 自动创建 |
| 事件触发封装 | `S3Trigger.EVENTS` 自动创建 EventBridge Rule |
| 漂移检测归属 | CloudFormation `detect-drift` 仍可检测 CDK 生成的栈 |
| 清理 | `cdk destroy` 删除 CloudFormation Stack；`auto_delete_objects` 用 Custom Resource 清桶 |

---

## 14. 完成标准

你能亲眼确认并解释以下 6 点：

1. `cdk synth` 生成的是标准 CloudFormation 模板，而不是某种 CDK 私有格式。
2. `cdk bootstrap` 会创建 `CDKToolkit` Stack，CDK 部署依赖它。
3. `S3SourceAction(trigger=S3Trigger.EVENTS)` 自动生成了 EventBridge Rule 和对应 IAM Role，不再需要像 Lab02 那样手工补。
4. Pipeline Role 和 CodeBuild Role 是 CDK 自动生成的，不再手写策略。
5. 手工改资源后，CloudFormation 漂移检测仍能发现 `MODIFIED`，`cdk deploy` 能修复。
6. `cdk destroy` 通过 `auto_delete_objects` 的自定义资源清空版本化桶；生产应谨慎使用该选项。

---

## 15. 一句话总结

CDK 不是替代 CloudFormation，而是**用 Python 写 CloudFormation**：你用 L2 Construct 少写样板，CDK 在 `synth` 时展开成 CFN 模板，`deploy` 时仍由 CloudFormation 执行变更集、回滚和漂移检测。  
下一步可以进入 Lab07（安全与最小权限）或继续 CDK 高级主题（Cross-stack、CDK Pipelines）。