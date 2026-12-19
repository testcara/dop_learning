# DOP Lab07：逆向 IaC —— 从已有 AWS 资源生成 CloudFormation 与 CDK

> 目标：在模拟“控制台手工创建遗留资源”的场景下，走通 DOP 的逆向 IaC 链路：  
> **已有 AWS 资源 → CloudFormation IaC Generator 扫描生成模板 → 导入/审查 → `cdk migrate` 转成 CDK L1 代码 / `CfnInclude` 内嵌模板**。  
> 重点理解：  
> - IaC Generator 能做什么、不能做什么  
> - 生成模板 ≠ 自动接管现有资源（导入现有资源需要 Import）  
> - `cdk migrate --from-path` 与 `CfnInclude` 的区别  
> - 逻辑 ID（Logical ID）、只写属性（Write-only properties）、删除保护风险  
> 区域：`us-east-1`  
> 前缀：`dop07`  
> 说明：本 Lab 使用独立资源，不影响 Lab01–Lab06。所有资源最后清理。

---

## 0. 逆向 IaC 的核心链路

```text
控制台/CLI 手工创建的资源（模拟遗留资源）
        │
        ▼
CloudFormation IaC Generator
  扫描账号资源 → 选择资源 → 生成 CloudFormation 模板
        │
        ├── 仅导出模板（不接管）
        │
        ├── 导入现有资源到 CloudFormation Stack
        │      （--import-existing-resources / 控制台 Import resources）
        │
        ▼
CloudFormation 模板 (YAML)
        │
        ├── cdk migrate --from-path / --from-stack
        │      → 转写为原生 CDK L1 (`Cfn*`) 代码，不再依赖原 YAML
        │
        └── CfnInclude
               → 在 CDK 中内嵌原模板，仍依赖外部模板文件
```

关键认知：

1. **IaC Generator 只负责“读资源并生成模板”**，不会自动把资源纳入 CloudFormation 栈管理。
2. 想真正接管已有资源，需要走 **Import existing resources**，且资源类型、逻辑 ID、属性必须匹配。
3. **`cdk migrate`** 是转写器，产出 L1 代码；**`CfnInclude`** 是包装器，产出 CDK 壳子但保留模板文件依赖。
4. 逆向不是无损：**只写属性**（如 RDS 密码、某些 Secret）无法读回，需要手工补。
5. 逻辑 ID 变化可能导致 CloudFormation **替换资源**，生产必须小心。
6. L1 代码冗长，后续应逐步重构为 L2/L3。

---

## 1. 前置检查与变量

```bash
export REGION=us-east-1
export P=dop07
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

export LEGACY_BUCKET=$P-legacy-$ACCOUNT_ID
export LEGACY_QUEUE=$P-legacy-queue-$ACCOUNT_ID
export GEN_TEMPLATE_NAME=$P-generated-template

echo "ACCOUNT_ID=$ACCOUNT_ID"
echo "LEGACY_BUCKET=$LEGACY_BUCKET"
echo "LEGACY_QUEUE=$LEGACY_QUEUE"

aws --version
node -v
cdk --version || npx aws-cdk --version
```

确认权限：本 Lab 需要 CloudFormation IaC Generator 相关权限（`cloudformation:StartResourceScan`、`DescribeResourceScan`、`ListResourceScanResources`、`CreateGeneratedTemplate`、`GetGeneratedTemplate`、`DescribeGeneratedTemplate`、`DeleteGeneratedTemplate`）。如果当前凭证不是管理员且报权限错，优先使用控制台路径，或临时用管理员凭证。

---

## 2. 模拟“遗留资源”：手工创建两个 AWS 资源

不要在 CloudFormation 里建，直接用 CLI 模拟控制台手工建，这样后面才能扫描出来。

```bash
# 1. 手工创建 S3 桶（带版本控制和标签）
aws s3api create-bucket \
  --region $REGION \
  --bucket $LEGACY_BUCKET

aws s3api put-bucket-versioning \
  --region $REGION \
  --bucket $LEGACY_BUCKET \
  --versioning-configuration Status=Enabled

aws s3api put-public-access-block \
  --region $REGION \
  --bucket $LEGACY_BUCKET \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

aws s3api put-bucket-tagging \
  --region $REGION \
  --bucket $LEGACY_BUCKET \
  --tagging 'TagSet=[{Key=env,Value=legacy},{Key=owner,Value=dop07}]'

# 2. 手工创建 SQS 队列
aws sqs create-queue \
  --region $REGION \
  --queue-name $LEGACY_QUEUE \
  --attributes VisibilityTimeout=30,MessageRetentionPeriod=345600 \
  --tags env=legacy,owner=dop07

aws sqs get-queue-url --region $REGION --queue-name $LEGACY_QUEUE --output text
```

确认资源存在：

```bash
aws s3api head-bucket --bucket $LEGACY_BUCKET --region $REGION && echo "bucket ok"
aws sqs get-queue-attributes \
  --region $REGION \
  --queue-url "$(aws sqs get-queue-url --region $REGION --queue-name $LEGACY_QUEUE --output text)" \
  --attribute-names All \
  --query 'Attributes.{VisibilityTimeout:VisibilityTimeout,Retention:MessageRetentionPeriod}' \
  --output table
```

---

## 3. 使用 CloudFormation IaC Generator 扫描并生成模板

### 3.1 控制台路径（推荐，最直观）

1. 打开 CloudFormation 控制台 → 左侧 **IaC generator**。
2. 点击 **Start scan**。
3. 等待扫描完成。
4. 在扫描结果中筛选/勾选：
   - `dop07-legacy-<account>`（S3 Bucket）
   - `dop07-legacy-queue-<account>`（SQS Queue）
5. 点击 **Create template**，命名 `dop07-generated-template`。
6. 等待生成完成，打开并 **Download** 模板 YAML/JSON，保存为 `/tmp/dop07-generated.yaml`。

> 如果控制台里找不到某些资源，说明该资源类型暂不被 IaC Generator 支持；本 Lab 选的 S3 桶和 SQS 队列通常支持。

### 3.2 CLI 路径（可选）

```bash
SCAN_ID=$(aws cloudformation start-resource-scan \
  --region $REGION \
  --resource-types "AWS::S3::Bucket" "AWS::SQS::Queue" \
  --query 'ResourceScanId' \
  --output text)

echo "SCAN_ID=$SCAN_ID"

for i in $(seq 1 60); do
  STATUS=$(aws cloudformation describe-resource-scan \
    --region $REGION \
    --resource-scan-id "$SCAN_ID" \
    --query 'Status' \
    --output text)
  echo "Scan status: $STATUS"
  [ "$STATUS" = "COMPLETE" ] && break
  sleep 10
done
```

列出扫描到的资源：

```bash
aws cloudformation list-resource-scan-resources \
  --region $REGION \
  --resource-scan-id "$SCAN_ID" \
  --query 'ResourceScanResources[].{Type:ResourceType,Identifier:ResourceIdentifier}' \
  --output table
```

从上面结果中挑选两个资源的 `ResourceType` 和 `ResourceIdentifier`，构造 `create-generated-template`。注意 `ResourceIdentifier` 是 JSON 字符串：

```bash
aws cloudformation create-generated-template \
  --region $REGION \
  --generated-template-name "$GEN_TEMPLATE_NAME" \
  --resources '[
    {
      "ResourceType": "AWS::S3::Bucket",
      "ResourceIdentifier": "{\"BucketName\":\"dop07-legacy-<ACCOUNT_ID>\"}"
    },
    {
      "ResourceType": "AWS::SQS::Queue",
      "ResourceIdentifier": "{\"QueueUrl\":\"https://sqs.us-east-1.amazonaws.com/<ACCOUNT_ID>/dop07-legacy-queue-<ACCOUNT_ID>\"}"
    }
  ]'

for i in $(seq 1 60); do
  STATUS=$(aws cloudformation describe-generated-template \
    --region $REGION \
    --generated-template-name "$GEN_TEMPLATE_NAME" \
    --query 'Status' \
    --output text)
  echo "Generated template status: $STATUS"
  [ "$STATUS" = "COMPLETE" ] && break
  sleep 10
done

aws cloudformation get-generated-template \
  --region $REGION \
  --generated-template-name "$GEN_TEMPLATE_NAME" \
  --query 'TemplateBody' \
  --output text > /tmp/$P-generated.yaml
```

查看生成的模板：

```bash
sed -n '1,120p' /tmp/$P-generated.yaml
```

### 3.3 观察生成模板的要点

你会看到类似：

- `AWS::S3::Bucket` 资源，带 `VersioningConfiguration`、`PublicAccessBlockConfiguration`、`Tags`。
- `AWS::SQS::Queue` 资源，带 `VisibilityTimeout`、`MessageRetentionPeriod`、`Tags`。
- 逻辑 ID 可能不是你在控制台看到的物理名，而是生成器自动生成的逻辑 ID（例如 `LegacyBucket...`）。

重点：

- 生成模板只是**模板**，还没有接管现有资源。
- 模板中会缺失只写属性（本例没有敏感只写属性，所以看起来完整；后面会解释生产场景）。
- 模板可能不会自动包含所有依赖关系（例如 SQS 的 DLQ、S3 的桶策略等），需要人工补。

---

## 4. 检查生成模板是否可直接创建栈（注意：不要重复创建同名资源）

因为模板里包含的是现有物理桶名/队列名，直接 `create-stack` 会报“资源已存在”。这里只做 **语法校验**：

```bash
aws cloudformation validate-template \
  --region $REGION \
  --template-body file:///tmp/$P-generated.yaml
```

预期返回 `Parameters` / `Capabilities` 等，不报语法错误。

> 如果要把现有资源真正纳入 CloudFormation 管理，必须使用 **Import existing resources**（CLI `aws cloudformation create-stack --import-existing-resources ...` 或控制台 Import resources）。这一步要求逻辑 ID、资源标识符和属性匹配，且部分资源类型不支持导入。本 Lab 不再深入导入栈，避免后续清理复杂；DOP 只需理解原理。

---

## 5. 路线 A：用 `cdk migrate` 转成原生 CDK L1 代码

在独立目录操作，避免和 `~/workspaces/cdk-demo` 混淆：

```bash
rm -rf ~/workspaces/dop07-migrate
mkdir -p ~/workspaces/dop07-migrate
cd ~/workspaces/dop07-migrate

cdk migrate --help | head -40
```

执行迁移（不同 CDK CLI 版本参数略有差异，若 `--stack-name` 报错，按 `--help` 调整）：

```bash
cdk migrate \
  --stack-name $P-migrated \
  --from-path /tmp/$P-generated.yaml \
  --language python
```

如果命令成功，会生成一个 CDK Python 项目结构。查看生成的文件：

```bash
ls -la
find . -maxdepth 3 -type f | sort
```

生成的项目通常会包含：

- `app.py`
- `requirements.txt`
- 某个 stack 文件，里面是 `CfnBucket`、`CfnQueue` 等 **L1 Construct**。

修复虚拟环境（如果你本机默认 `python3` 仍是 3.9）：

```bash
rm -rf .venv
python3.14 -m venv .venv
source .venv/bin/activate
pip install --upgrade pip
pip install -r requirements.txt
```

执行 `cdk synth` 验证：

```bash
cdk synth
```

观察生成代码特点：

1. 全是 `CfnBucket` / `CfnQueue` 这种 L1 构造，1:1 映射 CloudFormation。
2. 代码里直接使用物理桶名/队列名，**如果部署会冲突**（因为资源已存在）。所以 `cdk migrate` 产出适合做“接管后重构”，不是直接部署。
3. 不再依赖 `/tmp/$P-generated.yaml`。

查看 synth 输出：

```bash
ls -la cdk.out/
```

---

## 6. 路线 B：用 `CfnInclude` 内嵌原模板

`CfnInclude` 适合渐进式过渡：先让 CDK 应用能 synth 出原模板，再逐步重写为 L2。

```bash
cd ~/workspaces
rm -rf dop07-include
mkdir -p dop07-include
cd dop07-include

cdk init app --language python
```

如果 `cdk init` 自动创建 venv 失败（Python 3.9 问题），手动修复：

```bash
rm -rf .venv
python3.14 -m venv .venv
source .venv/bin/activate
pip install --upgrade pip
pip install -r requirements.txt
```

把生成模板复制进项目：

```bash
cp /tmp/$P-generated.yaml ./template.yaml
```

修改 stack 文件。先找文件名：

```bash
ls dop07_include/
```

编辑 `dop07_include/dop07_include_stack.py`，内容替换为：

```python
from aws_cdk import Stack
from aws_cdk import cloudformation_include as cfn_inc
from constructs import Construct


class Dop07IncludeStack(Stack):
    def __init__(self, scope: Construct, construct_id: str, **kwargs) -> None:
        super().__init__(scope, construct_id, **kwargs)

        cfn_inc.CfnInclude(
            self, "GeneratedTemplate",
            template_file="template.yaml",
            preserve_logical_ids=True,
        )
```

修改 `app.py` 中的 stack 类名引用为 `Dop07IncludeStack`（或直接保留模板生成的类名并替换内容，按你实际文件调整）。

执行：

```bash
source .venv/bin/activate
cdk synth
```

对比两条路线：

| 维度 | `cdk migrate` | `CfnInclude` |
|---|---|---|
| 产物 | 原生 L1 `Cfn*` 代码 | CDK 壳子 + 外部 YAML |
| 是否依赖原模板文件 | 否 | 是 |
| 适合 | 一次性转写后重构 | 渐进式迁移、临时嵌入 |
| 逻辑 ID 保留 | 通常保留生成器逻辑 ID | `preserve_logical_ids=True` 保留 |
| 后续改造成 L2 | 直接改代码 | 逐步替换 CfnInclude 内容 |

---

## 7. 只写属性与逆向 IaC 的局限

生产逆向时会遇到：

1. **只写属性无法读取**：例如 RDS `MasterUserPassword`、部分 Secrets Manager 值、KMS 导入密钥材料。生成模板中这些字段缺失，必须手工补（通常引用 Secrets Manager 或参数）。
2. **部分资源类型不支持扫描/生成**：IaC Generator 有支持矩阵，不在列表里的资源需手工处理或使用其他工具。
3. **逻辑 ID 与替换风险**：如果导入/迁移时改变了逻辑 ID，CloudFormation 会把它当作新资源创建并删除旧资源。`CfnInclude` 用 `preserve_logical_ids=True` 防止这个问题。
4. **生成的是 L1，不是最佳实践**：需要进一步重构为 L2/L3，补齐加密、日志、标签、最小权限。
5. **依赖关系可能不完整**：桶策略、事件规则、IAM 角色之间的引用关系需要人工审查。

---

## 8. DOP 考点映射

| 考点 | 本 Lab 观察点 |
|---|---|
| 逆向 IaC | IaC Generator 扫描现有资源并生成 CloudFormation 模板 |
| 接管已有资源 | 生成模板 ≠ 自动管理；需 Import existing resources |
| CloudFormation → CDK | `cdk migrate --from-path` 生成原生 L1 代码 |
| 渐进式迁移 | `CfnInclude` 内嵌模板，保留逻辑 ID |
| 逻辑 ID 稳定性 | `preserve_logical_ids=True` 避免资源替换 |
| 只写属性 | 生成模板会丢失密码等无法读回的字段 |
| 迁移限制 | 不是所有资源类型都支持扫描/生成/导入 |
| L1 vs L2 | migrate 产出 L1，需手工重构为 L2 |

---

## 9. 常见故障排查

| 现象 | 可能原因 | 修复 |
|---|---|---|
| `start-resource-scan` 权限报错 | 凭证缺 IaC Generator 权限 | 用管理员凭证或控制台操作 |
| 扫描结果找不到资源 | 资源类型不支持或扫描时间未到 | 等扫描 COMPLETE；换支持的资源类型 |
| `create-generated-template` 报 identifier 格式错 | `ResourceIdentifier` 需要 JSON 字符串 | 按示例用转义 JSON 字符串 |
| `cdk migrate` 报参数错误 | CDK CLI 版本参数差异 | `cdk migrate --help` 查看实际参数 |
| `cdk migrate` 项目 `pip install` 失败 | 默认 Python 3.9 | 用 `python3.14 -m venv .venv` 重建 |
| `cdk synth` 报找不到模板 | `CfnInclude` 路径不对 | 确认 `template.yaml` 在项目根或对应 stack 文件相对路径 |
| 直接部署报资源已存在 | 生成模板引用现有物理名 | 需要 Import 而不是 Create；或先改逻辑/物理名再新建 |

---

## 10. 清理

### 10.1 清理 CDK 本地项目与生成模板

```bash
cd ~/workspaces
rm -rf dop07-migrate dop07-include

aws cloudformation delete-generated-template \
  --region $REGION \
  --generated-template-name "$GEN_TEMPLATE_NAME" || true

rm -f /tmp/$P-generated.yaml
```

### 10.2 清理手工创建的遗留资源

```bash
# 清理 SQS
QUEUE_URL=$(aws sqs get-queue-url --region $REGION --queue-name $LEGACY_QUEUE --output text 2>/dev/null || true)
if [ -n "$QUEUE_URL" ]; then
  aws sqs delete-queue --region $REGION --queue-url "$QUEUE_URL" || true
fi

# 清理 S3 桶（版本化，需要删所有 Versions 和 DeleteMarkers）
empty_and_delete_bucket() {
  local bucket="$1"
  if ! aws s3api head-bucket --bucket "$bucket" --region $REGION >/dev/null 2>&1; then
    echo "bucket not found: $bucket"
    return 0
  fi

  while IFS=$'\t' read -r key vid; do
    [ -z "${key:-}" ] && continue
    aws s3api delete-object --bucket "$bucket" --key "$key" --version-id "$vid" --region $REGION >/dev/null 2>&1 || true
  done < <(aws s3api list-object-versions --bucket "$bucket" --region $REGION \
    --query 'Versions[].[Key,VersionId]' --output text 2>/dev/null || true)

  while IFS=$'\t' read -r key vid; do
    [ -z "${key:-}" ] && continue
    aws s3api delete-object --bucket "$bucket" --key "$key" --version-id "$vid" --region $REGION >/dev/null 2>&1 || true
  done < <(aws s3api list-object-versions --bucket "$bucket" --region $REGION \
    --query 'DeleteMarkers[].[Key,VersionId]' --output text 2>/dev/null || true)

  aws s3 rb "s3://$bucket" --region $REGION || true
}

empty_and_delete_bucket "$LEGACY_BUCKET"
```

---

## 11. 完成标准

你能亲眼确认并解释：

1. IaC Generator 扫描到了手工创建的 S3 桶和 SQS 队列，并生成了 CloudFormation 模板。
2. 生成模板只是模板，并没有自动把现有资源纳入 CloudFormation 栈管理。
3. `cdk migrate --from-path` 把模板转成了原生 L1 CDK 代码，代码里是 `CfnBucket` / `CfnQueue`。
4. `CfnInclude` 能在 CDK 中内嵌原模板，并可通过 `preserve_logical_ids=True` 保留逻辑 ID。
5. 逆向 IaC 存在只写属性丢失、逻辑 ID 替换、资源类型支持范围等限制。

---

## 12. 一句话总结

逆向 IaC 的标准流程是：**手工资源 → IaC Generator 扫描生成模板 →（可选）Import 接管 → `cdk migrate` 转 L1 / `CfnInclude` 渐进内嵌 → 人工补全只写属性并重构为 L2**。它不是一键魔法，而是带审查和手工修正的迁移工作流。