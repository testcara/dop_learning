# DOP Demo 学习路线 README

## 目标

为 AWS Certified DevOps Engineer – Professional（DOP）备考设计一套循序渐进的动手 Demo。

原则：

1. **先小后大**：先跑通单个服务，再做流水线。
2. **每个 Demo 只验证 1–2 个核心考点**。
3. **所有资源统一前缀**，方便清理。
4. **每个 Demo 独立可删除**，不依赖上一个 Demo 的残留资源。
5. **控制台能完成就用控制台**，CLI 只用于控制台做不到或容易错的步骤。

---

## 需要几个 Demo

建议：

- **核心 Demo：6 个**
- **可选进阶 Demo：3 个**

第一阶段只做：

```text
Lab1 → Lab2 → Lab3
```

跑通后再做 Lab4–Lab6，最后按需做 Lab7–Lab9。

---

## Demo 总览

| Demo | 名称 | 难度 | 是否核心 | 主要目的 |
|---|---|---|---|---|
| Lab1 | CodeBuild 单项目手动构建 | 低 | 是 | 理解 buildspec、S3 source、日志、artifact、CodeBuild 角色 |
| Lab2 | 最小 CodePipeline：S3 → CodeBuild → S3 | 中 | 是 | 理解 Stage/Action、Artifact 传递、流水线角色、事件触发 |
| Lab3 | 人工审批与失败门禁 | 中 | 是 | 理解 Manual Approval、Build 失败阻断、Reject 阻断 |
| Lab4 | 触发与通知 | 中 | 是 | 理解 EventBridge、SNS、CloudWatch Logs/Metrics、失败告警 |
| Lab5 | IaC 化重建最小流水线 | 中 | 是 | 理解 CloudFormation/CDK、变更集、回滚、漂移 |
| Lab6 | 安全与最小权限 | 中高 | 是 | 理解自建 IAM、KMS、S3 安全、Secrets Manager |
| Lab7 | 部署策略与回滚 | 高 | 可选 | 理解 CodeDeploy Lambda 蓝绿/金丝雀、告警回滚 |
| Lab8 | 多环境与跨账户 | 高 | 可选 | 理解 dev/prod 流水线、跨账户角色、制品桶策略 |
| Lab9 | 容器与供应链 | 高 | 可选 | 理解 ECR 镜像构建、扫描、CodeArtifact/缓存 |

---

## 统一约定

```bash
export REGION=us-east-1
export P=dop01
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
```

资源命名统一使用：

```text
$P-src-$ACCOUNT_ID
$P-artifacts-$ACCOUNT_ID
$P-deploy-$ACCOUNT_ID
$P-build
$P-pipeline
$P-codepipeline-role
$P-codebuild-role
```

每个 Demo 结束后执行对应清理步骤。清理顺序固定：

```text
CodePipeline → EventBridge → CodeBuild → CloudWatch Logs → S3 → IAM Role
```

---

## Lab1：CodeBuild 单项目手动构建

### 是什么

只创建一个 CodeBuild 项目：

```text
S3 source.zip → CodeBuild → S3 artifact
```

不创建 CodePipeline，不创建审批，不创建部署阶段。

### 目的

- 理解 `buildspec.yml` 的结构：`install / pre_build / build / artifacts`
- 理解 CodeBuild 如何从 S3 拉取源码
- 理解 CodeBuild 服务角色需要哪些权限
- 理解 CloudWatch Logs 中如何看 `pytest` 输出
- 理解构建成功/失败与 artifact 的关系

### 覆盖考点

- CodeBuild project configuration
- buildspec phases
- S3 source
- IAM service role
- CloudWatch Logs
- Build artifact

### 前置

- 一个 S3 source 桶
- 一个 S3 artifact 桶
- 一个 CodeBuild 服务角色

### 验收标准

1. 手动 Start build 成功。
2. CloudWatch Logs 中能看到 `pytest` 通过。
3. artifact 桶中出现构建产物。
4. 改坏 `app.py` 后 build 失败，日志中能看到 pytest 失败。
5. 能解释 CodeBuild 角色为什么需要 S3 和 CloudWatch Logs 权限。

### 注意

Lab1 的 CodeBuild Source 直接选 **S3**，不要选 CodePipeline。  
CodeBuild 控制台手动新建项目时，Source 里没有 CodePipeline 选项，这是正常的。

---

## Lab2：最小 CodePipeline

### 是什么

创建一条最小流水线：

```text
Source(S3) → Build(CodeBuild) → Deploy(S3)
```

没有 Approve，没有通知，没有 IaC。

### 目的

- 理解 Stage 和 Action 的区别
- 理解 `SourceOutput → Build`、`BuildOutput → Deploy` 的 artifact 传递
- 理解 CodePipeline 服务角色和 CodeBuild 服务角色是两个独立角色
- 理解 S3 Source 的变更触发方式
- 理解 CodePipeline 如何把源码 artifact 注入 CodeBuild

### 覆盖考点

- Pipeline stage/action orchestration
- Artifact passing
- CodePipeline service role vs CodeBuild service role
- S3 source action
- Event-driven trigger vs polling
- CodeBuild project source type in pipeline

### 前置

- Lab1 的源码包和 CodeBuild 基本概念
- 三个 S3 桶：source、artifact、deploy
- CodePipeline 服务角色

### 验收标准

1. 手动 Start pipeline execution，Source 和 Build 成功。
2. Deploy 阶段把 `BuildOutput` 写到 deploy 桶。
3. 上传新的 `source.zip` 后，流水线自动触发。
4. 能说明 `PollForSourceChanges=false` 时为什么还能自动触发。
5. 能说明 CodePipeline role 和 CodeBuild role 各自负责什么。

### 注意

Lab2 建议用 **CodePipeline 控制台创建流水线**，在 Build stage 选择 **Create new build project**。  
这样 AWS 会自动创建 Source 类型为 `CODEPIPELINE` 的 CodeBuild 项目，避免在 CodeBuild 控制台手动找 CodePipeline 源类型。

不要手工去 CodeBuild 控制台新建一个 Source=CodePipeline 的项目，因为控制台不提供这个选项。

---

## Lab3：人工审批与失败门禁

### 是什么

在 Lab2 流水线基础上增加：

```text
Source → Build → Approve → Deploy
```

并做三次实验：

1. 审批通过，Deploy 执行。
2. 审批拒绝，流水线 Failed。
3. 单元测试失败，Build Failed，Approve/Deploy 不执行。

### 目的

- 理解 Manual Approval 的阻断机制
- 理解 Approve 阶段 `InProgress` 状态和审批 token
- 理解 Build 失败如何阻断后续 Stage
- 理解 Reject 和 Timeout 都会导致流水线失败

### 覆盖考点

- Manual approval action
- Pipeline failure propagation
- Approval reject/timeout
- Build failure blocking downstream stages

### 前置

- Lab2 的最小流水线

### 验收标准

1. Build 成功后流水线停在 Approve，状态 `InProgress`。
2. 批准后 Deploy 执行成功。
3. Reject 后整条流水线 Failed，Deploy 不执行。
4. 改坏测试后 Build Failed，Approve 和 Deploy 不执行。
5. 能从 CodeBuild 日志定位 pytest 失败原因。

---

## Lab4：触发与通知

### 是什么

在流水线上增加可观测性：

- EventBridge 捕获流水线状态变化
- SNS 发送失败/审批通知
- CloudWatch Logs 查看 CodeBuild 日志
- 可选：CloudWatch Alarm 监控构建失败

### 目的

- 理解事件驱动触发和通知
- 理解 EventBridge rule → SNS 的基本链路
- 理解 CloudWatch Logs 和 Metrics 的区别
- 理解审批等待需要通知，否则会卡死

### 覆盖考点

- EventBridge event pattern
- SNS notification
- CloudWatch Logs/Metrics/Alarms
- Pipeline failure notification
- Approval notification

### 前置

- Lab3 流水线

### 验收标准

1. 流水线失败时收到 SNS 邮件或消息。
2. 流水线停在 Approve 时能收到通知。
3. 能在 CloudWatch Logs 中查到 CodeBuild 日志。
4. 能解释 EventBridge 规则和 S3 事件触发的关系。

---

## Lab5：IaC 化重建最小流水线

### 是什么

用 CloudFormation 或 CDK 重建 Lab2 的最小流水线：

```text
S3 Source → CodeBuild → S3 Deploy
```

不追求功能最全，重点是“用代码定义流水线”。

### 目的

- 理解 IaC 管理 CI/CD 资源
- 理解 CloudFormation 变更集和回滚
- 理解资源依赖和删除顺序
- 理解控制台手工创建和 IaC 的差异

### 覆盖考点

- CloudFormation/CDK
- Change set
- Rollback
- Drift
- Pipeline as code

### 前置

- Lab2 流水线已经跑通

### 验收标准

1. 用 IaC 创建 S3 桶、CodeBuild 项目、CodePipeline。
2. 修改模板后使用 change set 更新。
3. 能删除整个 stack 并清理资源。
4. 能说明手工创建和 IaC 创建的资源差异。

---

## Lab6：安全与最小权限

### 是什么

把 Lab2/Lab5 的 FullAccess 策略替换为最小权限，并增加：

- S3 Block Public Access
- S3 SSE-KMS 或 SSE-S3
- CodePipeline artifact store 使用 KMS CMK
- CodeBuild 使用 Secrets Manager 读取敏感配置
- 自建 IAM policy，限制到具体桶和具体项目

### 目的

- 理解最小权限原则
- 理解 KMS 在流水线 artifact 加密中的作用
- 理解 Secrets Manager 在 buildspec 中的使用
- 理解 S3 安全基线

### 覆盖考点

- Least privilege IAM
- KMS encryption
- Secrets Manager
- S3 security
- Cross-service permissions

### 前置

- Lab2 或 Lab5 流水线

### 验收标准

1. CodePipeline role 只能访问指定 artifact 桶和指定 CodeBuild 项目。
2. CodeBuild role 只能读 source 桶、写 artifact 桶、写日志。
3. artifact store 使用 KMS CMK。
4. buildspec 能从 Secrets Manager 读取一个测试 secret。
5. 能解释为什么生产不要用 FullAccess 托管策略。

---

## Lab7：部署策略与回滚（可选）

### 是什么

用 CodeDeploy 部署 Lambda，配置：

- 蓝绿或金丝雀
- CloudWatch Alarm
- 部署失败自动回滚

### 目的

- 理解部署策略
- 理解健康检查和告警回滚
- 理解 CodePipeline Deploy action 与 CodeDeploy 的配合

### 覆盖考点

- CodeDeploy deployment strategies
- Lambda alias
- CloudWatch alarm rollback
- Blue/green and canary

---

## Lab8：多环境与跨账户（可选）

### 是什么

设计 dev/prod 两条流水线，使用跨账户角色部署到不同账号。

### 目的

- 理解跨账户 IAM role
- 理解 artifact 桶 bucket policy
- 理解多环境流水线隔离

### 覆盖考点

- Cross-account deployment
- IAM trust policy
- S3 bucket policy
- Multi-account pipeline

---

## Lab9：容器与供应链（可选）

### 是什么

用 CodeBuild 构建 Docker 镜像并推送到 ECR，开启镜像扫描，流水线部署到 ECS 或 EKS。

### 目的

- 理解 ECR 镜像构建和扫描
- 理解容器部署流水线
- 理解依赖缓存和 CodeArtifact

### 覆盖考点

- ECR
- Docker build in CodeBuild
- Image scanning
- ECS/EKS deployment
- CodeArtifact/cache

---

## 推荐学习顺序

```text
第一阶段：Lab1 → Lab2 → Lab3
第二阶段：Lab4 → Lab5 → Lab6
第三阶段：Lab7 / Lab8 / Lab9 按需
```

如果时间有限，优先保证：

```text
Lab1 → Lab2 → Lab3 → Lab4 → Lab6
```

这 5 个最能覆盖 DOP 的 CI/CD、门禁、事件触发、监控和最小权限考点。

---

## 每个 Demo 的统一收尾

每个 Demo 完成后：

1. 记录你观察到的现象。
2. 记录失败时的日志位置。
3. 执行清理，顺序：Pipeline → EventBridge → CodeBuild → Logs → S3 → IAM。
4. 确认没有残留 S3 版本和 DeleteMarker。
5. 确认 IAM role 已 detach policy 后再删除。

---

## 一句话总结

先做 **Lab1 单 CodeBuild**，再做 **Lab2 最小流水线**，再做 **Lab3 审批门禁**。  
不要一开始就做完整四阶段流水线；先把 buildspec、artifact、角色、触发这四个基础打牢。