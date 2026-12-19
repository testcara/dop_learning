# DOP Lab05：IaC 化重建最小流水线（CloudFormation Pipeline as Code）

> 目标：用 CloudFormation 重建一条最小 CI/CD 流水线（S3 Source → CodeBuild → S3 Deploy），并亲眼看懂 DOP 的核心 IaC 考点：  
> - 用模板定义 S3 桶、IAM 角色、CodeBuild 项目、CodePipeline、EventBridge 触发规则  
> - **Change Set（变更集）** 先审查再执行  
> - 更新失败自动 **回滚（UPDATE_ROLLBACK_COMPLETE）**  
> - **漂移检测（Drift Detection）** 识别手工改动  
> - 删除栈时的依赖顺序与版本化 S3 桶清理  
> 区域：`us-east-1`  
> 说明：本 Lab 默认使用前缀 `dop05`，与 Lab04 的 `dop01` 隔离；如果你已清理 Lab04，也可以把 `P` 改成 `dop01`。  
> 本 Lab 不创建 Manual Approval，聚焦 IaC 本身；审批可在 Lab06 安全/最小权限前按需加回。

---

## 0. 本 Lab 与 Lab04 的关键差异

| 维度 | Lab04 | Lab05 |
|---|---|---|
| 资源创建方式 | 控制台 + CLI 手工创建 | **CloudFormation 模板定义** |
| 流水线结构 | Source → Build → Approve → Deploy + 通知 | 最小 Source → Build → Deploy（可扩展） |
| 权限策略 | 托管 FullAccess + 补充策略 | 模板内显式 S3/Logs/CodeBuild 权限（更接近最小权限） |
| 触发规则 | 手工/控制台生成 EventBridge | **模板内声明 `AWS::Events::Rule`** |
| 变更管理 | 直接改资源 | **Change Set 审查 → Execute** |
| 失败处理 | 手工重试 | 模板更新失败 → **自动回滚** |
| 合规检查 | 无 | **Detect Drift** 检查手工漂移 |
| 清理方式 | 脚本按顺序删 | **Delete Stack**（先清空版本化桶） |

> 核心认知：**Pipeline as Code 不是“把命令写进脚本”，而是把桶、角色、项目、流水线、触发规则全部声明成有依赖关系的资源图，由 CloudFormation 统一创建、更新、回滚和删除。**

---

## 1. 实验架构（CloudFormation 资源图）

```text
CloudFormation Stack: dop05-pipeline-stack
  │
  ├── S3 Bucket: dop05-src-<account>        (Versioning=Enabled, BPA=on)
  ├── S3 Bucket: dop05-artifacts-<account>  (BPA=on)
  ├── S3 Bucket: dop05-deploy-<account>     (BPA=on)
  │
  ├── IAM Role: dop05-codebuild-role
  │     trust: codebuild.amazonaws.com
  │     perms: S3 source/artifacts + CloudWatch Logs
  │
  ├── IAM Role: dop05-codepipeline-role
  │     trust: codepipeline.amazonaws.com
  │     perms: S3 source/artifacts/deploy + codebuild:StartBuild/BatchGetBuilds
  │
  ├── IAM Role: dop05-events-role
  │     trust: events.amazonaws.com
  │     perms: codepipeline:StartPipelineExecution
  │
  ├── CodeBuild Project: dop05-build
  │     Source=CODEPIPELINE, Artifacts=CODEPIPELINE
  │
  ├── CodePipeline: dop05-pipeline
  │     Stage Source (S3) → Stage Build (CodeBuild) → Stage Deploy (S3)
  │     PollForSourceChanges=false
  │
  └── EventBridge Rule: dop05-s3-source-rule
        S3 ObjectCreated (source.zip) → StartPipelineExecution
```

---

## 2. 前置检查与变量

```bash
cd ~/workspaces/ssa
source .venv/bin/activate

export REGION=us-east-1
export P=dop05
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

export STACK_NAME=$P-pipeline-stack
export SRC_BUCKET=$P-src-$ACCOUNT_ID
export ART_BUCKET=$P-artifacts-$ACCOUNT_ID
export DEP_BUCKET=$P-deploy-$ACCOUNT_ID
export PROJECT_NAME=$P-build
export PIPELINE_NAME=$P-pipeline

echo "ACCOUNT_ID=$ACCOUNT_ID"
echo "STACK_NAME=$STACK_NAME"
echo "SRC_BUCKET=$SRC_BUCKET"
echo "ART_BUCKET=$ART_BUCKET"
echo "DEP_BUCKET=$DEP_BUCKET"

# 确认没有同名栈
aws cloudformation describe-stacks \
  --region $REGION \
  --stack-name $STACK_NAME \
  --query 'Stacks[0].StackStatus' \
  --output text 2>/dev/null || echo "stack not exists, good"
```

如果之前跑过 Lab05，先执行第 12 节清理。

---

## 3. 准备本地源码包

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

先不上传 `source.zip`，等栈创建好、EventBridge 规则就绪后再上传，这样可以同时验证“模板创建 + 自动触发”。

---

## 4. 编写 CloudFormation 模板

保存为 `~/workspaces/ssa/$P-pipeline-stack.yaml`：

```bash
cat > ~/workspaces/ssa/$P-pipeline-stack.yaml <<'EOF'
AWSTemplateFormatVersion: '2010-09-09'
Description: DOP Lab05 minimal CodePipeline + CodeBuild stack (S3 Source -> CodeBuild -> S3 Deploy)

Parameters:
  ProjectPrefix:
    Type: String
    Default: dop05
    AllowedPattern: '[a-z0-9-]+'
    Description: Prefix for all resources

  SourceObjectKey:
    Type: String
    Default: source.zip
    Description: S3 object key in Source bucket

Resources:
  SourceBucket:
    Type: AWS::S3::Bucket
    Properties:
      BucketName: !Sub '${ProjectPrefix}-src-${AWS::AccountId}'
      VersioningConfiguration:
        Status: Enabled
      PublicAccessBlockConfiguration:
        BlockPublicAcls: true
        BlockPublicPolicy: true
        IgnorePublicAcls: true
        RestrictPublicBuckets: true

  ArtifactsBucket:
    Type: AWS::S3::Bucket
    Properties:
      BucketName: !Sub '${ProjectPrefix}-artifacts-${AWS::AccountId}'
      PublicAccessBlockConfiguration:
        BlockPublicAcls: true
        BlockPublicPolicy: true
        IgnorePublicAcls: true
        RestrictPublicBuckets: true

  DeployBucket:
    Type: AWS::S3::Bucket
    Properties:
      BucketName: !Sub '${ProjectPrefix}-deploy-${AWS::AccountId}'
      PublicAccessBlockConfiguration:
        BlockPublicAcls: true
        BlockPublicPolicy: true
        IgnorePublicAcls: true
        RestrictPublicBuckets: true

  CodeBuildRole:
    Type: AWS::IAM::Role
    Properties:
      RoleName: !Sub '${ProjectPrefix}-codebuild-role'
      AssumeRolePolicyDocument:
        Version: '2012-10-17'
        Statement:
          - Effect: Allow
            Principal:
              Service: codebuild.amazonaws.com
            Action: sts:AssumeRole
      Policies:
        - PolicyName: codebuild-access
          PolicyDocument:
            Version: '2012-10-17'
            Statement:
              - Effect: Allow
                Action:
                  - logs:CreateLogGroup
                  - logs:CreateLogStream
                  - logs:PutLogEvents
                Resource:
                  - !Sub 'arn:aws:logs:${AWS::Region}:${AWS::AccountId}:log-group:/aws/codebuild/${ProjectPrefix}-build'
                  - !Sub 'arn:aws:logs:${AWS::Region}:${AWS::AccountId}:log-group:/aws/codebuild/${ProjectPrefix}-build:*'
              - Effect: Allow
                Action:
                  - s3:GetBucketVersioning
                  - s3:ListBucket
                Resource:
                  - !GetAtt SourceBucket.Arn
                  - !GetAtt ArtifactsBucket.Arn
              - Effect: Allow
                Action:
                  - s3:GetObject
                  - s3:GetObjectVersion
                Resource:
                  - !Sub 'arn:aws:s3:::${SourceBucket}/*'
              - Effect: Allow
                Action:
                  - s3:GetObject
                  - s3:PutObject
                Resource:
                  - !Sub 'arn:aws:s3:::${ArtifactsBucket}/*'

  CodePipelineRole:
    Type: AWS::IAM::Role
    Properties:
      RoleName: !Sub '${ProjectPrefix}-codepipeline-role'
      AssumeRolePolicyDocument:
        Version: '2012-10-17'
        Statement:
          - Effect: Allow
            Principal:
              Service: codepipeline.amazonaws.com
            Action: sts:AssumeRole
      Policies:
        - PolicyName: codepipeline-access
          PolicyDocument:
            Version: '2012-10-17'
            Statement:
              - Effect: Allow
                Action:
                  - s3:GetBucketVersioning
                  - s3:GetBucketLocation
                  - s3:GetBucketAcl
                  - s3:ListBucket
                Resource:
                  - !GetAtt SourceBucket.Arn
                  - !GetAtt ArtifactsBucket.Arn
                  - !GetAtt DeployBucket.Arn
              - Effect: Allow
                Action:
                  - s3:GetObject
                  - s3:GetObjectVersion
                Resource:
                  - !Sub 'arn:aws:s3:::${SourceBucket}/*'
                  - !Sub 'arn:aws:s3:::${ArtifactsBucket}/*'
              - Effect: Allow
                Action:
                  - s3:PutObject
                  - s3:PutObjectAcl
                Resource:
                  - !Sub 'arn:aws:s3:::${ArtifactsBucket}/*'
                  - !Sub 'arn:aws:s3:::${DeployBucket}/*'
              - Effect: Allow
                Action:
                  - codebuild:StartBuild
                  - codebuild:BatchGetBuilds
                Resource: !GetAtt CodeBuildProject.Arn

  CodeBuildProject:
    Type: AWS::CodeBuild::Project
    Properties:
      Name: !Sub '${ProjectPrefix}-build'
      Description: Managed by CloudFormation
      ServiceRole: !GetAtt CodeBuildRole.Arn
      Source:
        Type: CODEPIPELINE
        BuildSpec: buildspec.yml
      Artifacts:
        Type: CODEPIPELINE
      Environment:
        Type: LINUX_CONTAINER
        ComputeType: BUILD_GENERAL1_SMALL
        Image: aws/codebuild/standard:7.0
      LogsConfig:
        CloudWatchLogs:
          Status: ENABLED
          GroupName: !Sub '/aws/codebuild/${ProjectPrefix}-build'

  Pipeline:
    Type: AWS::CodePipeline::Pipeline
    Properties:
      Name: !Sub '${ProjectPrefix}-pipeline'
      RoleArn: !GetAtt CodePipelineRole.Arn
      ArtifactStore:
        Type: S3
        Location: !Ref ArtifactsBucket
      Stages:
        - Name: Source
          Actions:
            - Name: S3Source
              ActionTypeId:
                Category: Source
                Owner: AWS
                Provider: S3
                Version: '1'
              Configuration:
                S3Bucket: !Ref SourceBucket
                S3ObjectKey: !Ref SourceObjectKey
                PollForSourceChanges: 'false'
              OutputArtifacts:
                - Name: SourceArtifact
              RunOrder: 1
        - Name: Build
          Actions:
            - Name: UnitTest
              ActionTypeId:
                Category: Build
                Owner: AWS
                Provider: CodeBuild
                Version: '1'
              Configuration:
                ProjectName: !Ref CodeBuildProject
              InputArtifacts:
                - Name: SourceArtifact
              OutputArtifacts:
                - Name: BuildArtifact
              RunOrder: 1
        - Name: Deploy
          Actions:
            - Name: PublishArtifact
              ActionTypeId:
                Category: Deploy
                Owner: AWS
                Provider: S3
                Version: '1'
              Configuration:
                BucketName: !Ref DeployBucket
                ObjectKey: !Sub 'build/#{codepipeline.PipelineExecutionId}/build-output.zip'
                Extract: 'false'
              InputArtifacts:
                - Name: BuildArtifact
              RunOrder: 1

  EventsRole:
    Type: AWS::IAM::Role
    Properties:
      RoleName: !Sub '${ProjectPrefix}-events-role'
      AssumeRolePolicyDocument:
        Version: '2012-10-17'
        Statement:
          - Effect: Allow
            Principal:
              Service: events.amazonaws.com
            Action: sts:AssumeRole
      Policies:
        - PolicyName: start-pipeline
          PolicyDocument:
            Version: '2012-10-17'
            Statement:
              - Effect: Allow
                Action: codepipeline:StartPipelineExecution
                Resource: !GetAtt Pipeline.Arn

  SourceEventRule:
    Type: AWS::Events::Rule
    Properties:
      Name: !Sub '${ProjectPrefix}-s3-source-rule'
      EventPattern:
        source:
          - aws.s3
        detail-type:
          - Object Created
        detail:
          bucket:
            name:
              - !Ref SourceBucket
          object:
            key:
              - !Ref SourceObjectKey
      Targets:
        - Id: StartPipeline
          Arn: !GetAtt Pipeline.Arn
          RoleArn: !GetAtt EventsRole.Arn

Outputs:
  PipelineName:
    Value: !Ref Pipeline
  SourceBucketName:
    Value: !Ref SourceBucket
  ArtifactsBucketName:
    Value: !Ref ArtifactsBucket
  DeployBucketName:
    Value: !Ref DeployBucket
  CodeBuildProjectName:
    Value: !Ref CodeBuildProject
EOF

# 本地校验模板语法
aws cloudformation validate-template \
  --region $REGION \
  --template-body file://$P-pipeline-stack.yaml
```

---

## 5. 用 Change Set 创建栈（先审查再执行）

> DOP 考点：**变更集不是多此一举**。它让你在执行前看清 Add / Modify / Remove，避免直接 `create-stack` 或 `update-stack` 盲改。

```bash
CHANGE_SET_NAME=$P-create-cs

aws cloudformation create-change-set \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $CHANGE_SET_NAME \
  --template-body file://$P-pipeline-stack.yaml \
  --parameters ParameterKey=ProjectPrefix,ParameterValue=$P \
               ParameterKey=SourceObjectKey,ParameterValue=source.zip \
  --capabilities CAPABILITY_IAM \
  --change-set-type CREATE

# 等待变更集创建完成
aws cloudformation wait change-set-create-complete \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $CHANGE_SET_NAME

# 审查变更集
aws cloudformation describe-change-set \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $CHANGE_SET_NAME \
  --query 'Changes[].ResourceChange.{Action:Action,LogicalId:LogicalResourceId,Type:ResourceType,Replacement:Replacement}' \
  --output table

# 执行变更集
aws cloudformation execute-change-set \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $CHANGE_SET_NAME

# 等待栈创建完成
aws cloudformation wait stack-create-complete \
  --region $REGION \
  --stack-name $STACK_NAME

aws cloudformation describe-stacks \
  --region $REGION \
  --stack-name $STACK_NAME \
  --query 'Stacks[0].{Status:StackStatus,Outputs:Outputs}' \
  --output json
```

查看栈输出：

```bash
aws cloudformation describe-stacks \
  --region $REGION \
  --stack-name $STACK_NAME \
  --query 'Stacks[0].Outputs[].{Key:OutputKey,Value:OutputValue}' \
  --output table
```

预期输出包含：

```text
PipelineName         = dop05-pipeline
SourceBucketName     = dop05-src-<account>
ArtifactsBucketName  = dop05-artifacts-<account>
DeployBucketName     = dop05-deploy-<account>
CodeBuildProjectName = dop05-build
```

验证 EventBridge 规则已由模板创建：

```bash
aws events list-rules --region $REGION \
  --query "Rules[?contains(Name, '$P')].{Name:Name,State:State}" \
  --output table
```

---

## 6. 上传源码并验证自动触发

```bash
aws s3 cp /tmp/$P-src/source.zip s3://$SRC_BUCKET/source.zip --region $REGION
```

等 30–60 秒，查看流水线执行：

```bash
aws codepipeline list-pipeline-executions \
  --region $REGION \
  --pipeline-name $PIPELINE_NAME \
  --max-items 3 \
  --query 'pipelineExecutionSummaries[].{Id:pipelineExecutionId,Status:status,Trigger:trigger.triggerType}' \
  --output table
```

等待 Deploy 成功：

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

aws s3 ls s3://$DEP_BUCKET/build/ --region $REGION
```

预期看到 `build/<executionId>/build-output.zip`。

---

## 7. 变更集更新（Change Set Update）

### 7.1 修改模板（添加一个环境变量，模拟变更）

在 `CodeBuildProject` 的 `Environment` 下增加 `EnvironmentVariables`。用 Python 或手工编辑都可以，这里直接演示改模板：

```bash
python3 - <<'PY'
import os
p = os.environ["P"]
path = os.path.expanduser(f"~/workspaces/ssa/{p}-pipeline-stack.yaml")
with open(path) as f:
    text = f.read()

old = """      Environment:
        Type: LINUX_CONTAINER
        ComputeType: BUILD_GENERAL1_SMALL
        Image: aws/codebuild/standard:7.0"""

new = """      Environment:
        Type: LINUX_CONTAINER
        ComputeType: BUILD_GENERAL1_SMALL
        Image: aws/codebuild/standard:7.0
        EnvironmentVariables:
          - Name: APP_ENV
            Type: PLAINTEXT
            Value: lab05-v2"""

assert old in text
text = text.replace(old, new)

with open(path, "w") as f:
    f.write(text)
print("Template updated with APP_ENV=lab05-v2")
PY
```

### 7.2 创建更新变更集并审查

```bash
UPDATE_CS=$P-update-cs-1

aws cloudformation create-change-set \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $UPDATE_CS \
  --template-body file://$P-pipeline-stack.yaml \
  --parameters ParameterKey=ProjectPrefix,ParameterValue=$P \
               ParameterKey=SourceObjectKey,ParameterValue=source.zip \
  --capabilities CAPABILITY_IAM \
  --change-set-type UPDATE

aws cloudformation wait change-set-create-complete \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $UPDATE_CS

aws cloudformation describe-change-set \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $UPDATE_CS \
  --query 'Changes[].ResourceChange.{Action:Action,LogicalId:LogicalResourceId,Type:ResourceType,Replacement:Replacement}' \
  --output table
```

预期看到 `CodeBuildProject` 为 `Modify`，且 `Replacement` 为 `False`。

### 7.3 执行更新

```bash
aws cloudformation execute-change-set \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $UPDATE_CS

aws cloudformation wait stack-update-complete \
  --region $REGION \
  --stack-name $STACK_NAME

aws codebuild batch-get-projects \
  --region $REGION \
  --names $PROJECT_NAME \
  --query 'projects[0].environment.environmentVariables' \
  --output table
```

预期看到 `APP_ENV = lab05-v2`。

---

## 8. 故意制造更新失败并观察自动回滚

> DOP 考点：CloudFormation 更新失败会自动回滚到上一个已知良好状态，栈状态变为 `UPDATE_ROLLBACK_COMPLETE`。

### 8.1 给 CodeBuildRole 附加一个不存在的托管策略 ARN

```bash
python3 - <<'PY'
import os
p = os.environ["P"]
path = os.path.expanduser(f"~/workspaces/ssa/{p}-pipeline-stack.yaml")
with open(path) as f:
    text = f.read()

old = """      RoleName: !Sub '${ProjectPrefix}-codebuild-role'
      AssumeRolePolicyDocument:"""

new = """      RoleName: !Sub '${ProjectPrefix}-codebuild-role'
      ManagedPolicyArns:
        - arn:aws:iam::aws:policy/NonExistentPolicyForRollbackDemo
      AssumeRolePolicyDocument:"""

assert old in text
text = text.replace(old, new)

with open(path, "w") as f:
    f.write(text)
print("Injected invalid managed policy ARN for rollback demo")
PY
```

### 8.2 用变更集触发更新

```bash
ROLLBACK_CS=$P-rollback-cs

aws cloudformation create-change-set \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $ROLLBACK_CS \
  --template-body file://$P-pipeline-stack.yaml \
  --parameters ParameterKey=ProjectPrefix,ParameterValue=$P \
               ParameterKey=SourceObjectKey,ParameterValue=source.zip \
  --capabilities CAPABILITY_IAM \
  --change-set-type UPDATE

aws cloudformation wait change-set-create-complete \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $ROLLBACK_CS

aws cloudformation execute-change-set \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $ROLLBACK_CS

# 等待更新，预期失败；wait 会返回非零
aws cloudformation wait stack-update-complete \
  --region $REGION \
  --stack-name $STACK_NAME || echo "update failed as expected"

# 观察回滚状态
aws cloudformation describe-stacks \
  --region $REGION \
  --stack-name $STACK_NAME \
  --query 'Stacks[0].{Status:StackStatus,Reason:StackStatusReason}' \
  --output table
```

预期状态：

```text
UPDATE_ROLLBACK_COMPLETE
```

验证 `APP_ENV` 仍然保留，角色没有坏的策略：

```bash
aws codebuild batch-get-projects \
  --region $REGION \
  --names $PROJECT_NAME \
  --query 'projects[0].environment.environmentVariables' \
  --output table

aws iam list-attached-role-policies \
  --role-name $P-codebuild-role \
  --output table
```

### 8.3 清理坏模板，恢复正确模板

```bash
python3 - <<'PY'
import os
p = os.environ["P"]
path = os.path.expanduser(f"~/workspaces/ssa/{p}-pipeline-stack.yaml")
with open(path) as f:
    text = f.read()

text = text.replace(
"""      ManagedPolicyArns:
        - arn:aws:iam::aws:policy/NonExistentPolicyForRollbackDemo
""", "")

with open(path, "w") as f:
    f.write(text)
print("Removed invalid managed policy ARN")
PY
```

---

## 9. 漂移检测（Drift Detection）

### 9.1 手工制造漂移

把 CodeBuild 项目的描述从 `Managed by CloudFormation` 改成 `manual drift`：

```bash
aws codebuild update-project \
  --region $REGION \
  --name $PROJECT_NAME \
  --description "manual drift"

aws codebuild batch-get-projects \
  --region $REGION \
  --names $PROJECT_NAME \
  --query 'projects[0].description' \
  --output text
```

### 9.2 启动漂移检测

```bash
DRIFT_ID=$(aws cloudformation detect-drift \
  --region $REGION \
  --stack-name $STACK_NAME \
  --query 'StackDriftDetectionId' \
  --output text)

echo "DRIFT_ID=$DRIFT_ID"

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
```

### 9.3 查看漂移结果

```bash
aws cloudformation describe-stack-resource-drifts \
  --region $REGION \
  --stack-name $STACK_NAME \
  --stack-resource-drift-status-filters MODIFIED \
  --query 'StackResourceDrifts[].{LogicalId:LogicalResourceId,Type:ResourceType,Status:StackResourceDriftStatus,Diff:PropertyDifferences}' \
  --output json
```

预期看到：

- `CodeBuildProject` 状态为 `MODIFIED`
- `PropertyDifferences` 中包含 `Description` 的期望值 vs 实际值。

### 9.4 修复漂移

最简单：用正确模板再走一次变更集更新，把 `Description` 改回 `Managed by CloudFormation`。

```bash
FIX_CS=$P-fix-drift-cs

aws cloudformation create-change-set \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $FIX_CS \
  --template-body file://$P-pipeline-stack.yaml \
  --parameters ParameterKey=ProjectPrefix,ParameterValue=$P \
               ParameterKey=SourceObjectKey,ParameterValue=source.zip \
  --capabilities CAPABILITY_IAM \
  --change-set-type UPDATE

aws cloudformation wait change-set-create-complete \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $FIX_CS

aws cloudformation execute-change-set \
  --region $REGION \
  --stack-name $STACK_NAME \
  --change-set-name $FIX_CS

aws cloudformation wait stack-update-complete \
  --region $REGION \
  --stack-name $STACK_NAME
```

重新检测：

```bash
DRIFT_ID=$(aws cloudformation detect-drift \
  --region $REGION \
  --stack-name $STACK_NAME \
  --query 'StackDriftDetectionId' \
  --output text)

for i in $(seq 1 30); do
  STATUS=$(aws cloudformation describe-stack-drift-detection-status \
    --region $REGION \
    --stack-drift-detection-id "$DRIFT_ID" \
    --query 'DetectionStatus' \
    --output text)
  [ "$STATUS" = "DETECTION_COMPLETE" ] && break
  sleep 5
done

aws cloudformation describe-stacks \
  --region $REGION \
  --stack-name $STACK_NAME \
  --query 'Stacks[0].DriftInformation' \
  --output json
```

预期：

```json
{
  "StackDriftStatus": "IN_SYNC",
  "LastCheckTimestamp": "..."
}
```

---

## 10. 观察细节与 DOP 考点映射

```bash
# 栈资源列表与依赖
aws cloudformation list-stack-resources \
  --region $REGION \
  --stack-name $STACK_NAME \
  --query 'StackResourceSummaries[].{LogicalId:LogicalResourceId,Type:ResourceType,Status:ResourceStatus}' \
  --output table

# 栈事件（排查失败原因）
aws cloudformation describe-stack-events \
  --region $REGION \
  --stack-name $STACK_NAME \
  --max-items 20 \
  --query 'StackEvents[].{Time:Timestamp,LogicalId:LogicalResourceId,Status:ResourceStatus,Reason:ResourceStatusReason}' \
  --output table
```

| 考点 | 本 Lab 观察点 |
|---|---|
| Pipeline as Code | 桶、角色、CodeBuild、CodePipeline、EventBridge 全部在模板中声明 |
| Change Set | 执行前能看到 Add / Modify / Remove 和 Replacement 标记 |
| 参数化 | `ProjectPrefix` 和 `SourceObjectKey` 由 Parameters 控制 |
| 输出 | `Outputs` 暴露桶名、流水线名、项目名 |
| 显式 IAM 策略 | 模板内按资源 ARN 授权 S3 / Logs / CodeBuild，不是 FullAccess |
| EventBridge 触发 | 模板内 `AWS::Events::Rule` 监听 S3 ObjectCreated |
| 自动回滚 | 非法托管策略 ARN 导致 `UPDATE_ROLLBACK_COMPLETE` |
| 漂移检测 | 手工改 CodeBuild 描述后 `MODIFIED`，修复后 `IN_SYNC` |
| 删除依赖顺序 | 先删栈，版本化桶若未清空会导致删除失败 |

---

## 11. 常见故障排查

| 现象 | 可能原因 | 修复 |
|---|---|---|
| `create-change-set` 报 `No updates are to be performed` | 模板和当前栈无差异 | 确认模板确实改了再建变更集 |
| `validate-template` 报 YAML 错误 | 缩进或 `!Sub` / `!GetAtt` 写错 | 对照模板检查缩进 |
| 栈创建卡在 `CREATE_IN_PROGRESS` | IAM 角色传播延迟 | 等待即可 |
| 栈创建失败 `ROLLBACK_COMPLETE` | 查看 `describe-stack-events` 的 `ResourceStatusReason` | 常见为桶名冲突或 IAM 权限不足 |
| 上传 `source.zip` 不触发 | EventBridge 规则未创建或 object key 不匹配 | 检查 `SourceEventRule` 和对象键 |
| 流水线 Source 报 `PermissionError` | 模板中角色缺 S3 桶级/对象级权限或 KMS 权限 | 检查 `CodePipelineRole` 策略 |
| 更新栈失败但没回滚 | 可能是变更集创建阶段就失败 | 看 `describe-change-set` 的 `StatusReason` |
| `delete-stack` 报 `BucketNotEmpty` | 版本化 Source 桶有历史版本 | 先清空 Versions 和 DeleteMarkers 再删栈 |
| 漂移检测无结果 | 只改了标签或未受管属性 | 修改模板中声明的属性，如 Description |

---

## 12. 清理

删除栈时，**先删栈，再处理删除失败的版本化桶**；或先清空桶再删栈。下面脚本按安全顺序执行：

```bash
#!/usr/bin/env bash
# DOP Lab05 cleanup
set -uo pipefail

REGION="${REGION:-us-east-1}"
P="${P:-dop05}"
ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text)}"

STACK_NAME="${STACK_NAME:-$P-pipeline-stack}"
SRC_BUCKET="${SRC_BUCKET:-$P-src-$ACCOUNT_ID}"
ART_BUCKET="${ART_BUCKET:-$P-artifacts-$ACCOUNT_ID}"
DEP_BUCKET="${DEP_BUCKET:-$P-deploy-$ACCOUNT_ID}"

log() { echo "[cleanup-lab05] $*"; }

empty_and_delete_bucket() {
  local bucket="$1"
  if ! aws s3api head-bucket --bucket "$bucket" --region "$REGION" >/dev/null 2>&1; then
    log "bucket not found: $bucket"
    return 0
  fi
  log "emptying bucket: $bucket"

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
}

# 1. 先清空三个桶，避免 delete-stack 卡在 BucketNotEmpty
log "1/3 Empty S3 buckets before stack deletion"
empty_and_delete_bucket "$SRC_BUCKET"
empty_and_delete_bucket "$ART_BUCKET"
empty_and_delete_bucket "$DEP_BUCKET"

# 2. 删除 CloudFormation 栈（会删除角色、CodeBuild 项目、流水线、EventBridge 规则和桶）
log "2/3 Delete stack: $STACK_NAME"
aws cloudformation delete-stack --region "$REGION" --stack-name "$STACK_NAME" || true

# 等待删除完成（如果栈不存在会快速返回）
aws cloudformation wait stack-delete-complete --region "$REGION" --stack-name "$STACK_NAME" || log "stack delete wait finished with warning"

# 3. 如果桶仍然残留（例如删栈前未清空），再清一次并删桶
log "3/3 Ensure buckets deleted"
for b in "$SRC_BUCKET" "$ART_BUCKET" "$DEP_BUCKET"; do
  empty_and_delete_bucket "$b"
  aws s3 rb "s3://$b" --region "$REGION" >/dev/null 2>&1 || true
done

# 清理本地临时文件
rm -rf "/tmp/$P-src" 2>/dev/null || true
rm -f "/tmp/$P-"*.json 2>/dev/null || true

log "Done."
```

执行：

```bash
chmod +x cleanup-lab05.sh
./cleanup-lab05.sh
```

> 注意：模板里的桶没有设置 `DeletionPolicy: Retain`，所以栈删除时会尝试删除桶；如果桶非空（包括历史版本），必须先清空，否则栈会卡在 `DELETE_FAILED`。这也是生产上需要谨慎给 S3 桶设 `DeletionPolicy: Retain` 的原因。

---

## 13. 完成标准

你能亲眼确认并解释以下 6 点：

1. 一条完整的最小流水线（桶、角色、CodeBuild、CodePipeline、EventBridge）能由单个 CloudFormation 模板创建。
2. Change Set 在执行前能看清 `Add / Modify` 和 `Replacement` 标记。
3. 模板更新失败时，栈自动回滚到 `UPDATE_ROLLBACK_COMPLETE`，原有资源保持不变。
4. 手工修改 CodeBuild 描述后，Drift Detection 能标记 `MODIFIED` 并给出属性差异；修复后回到 `IN_SYNC`。
5. 删除栈前必须清空版本化 S3 桶，否则删除会失败。
6. 能说出 IaC 相比控制台手工创建的优势：可重复、可审查、可回滚、可检测漂移。

---

## 14. 一句话总结

Lab05 的核心不是“把 Lab02 用 YAML 重写一遍”，而是让你掌握 **CloudFormation 的生命周期**：变更集审查、失败自动回滚、漂移检测、以及删除时的资源依赖与桶清理。  
下一步 Lab06 会在这条 IaC 流水线上做安全加固：最小权限、KMS、Secrets Manager 和 S3 安全基线。