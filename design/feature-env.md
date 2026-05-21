# Feature 环境技术方案

> 状态：draft  
> 作者：max.zhang  
> 最后更新：2026-05-20

## 1. 背景与目标

当前 kubedl 项目只有 dev / pre / prod 三套静态环境，每条 feature 分支在被合入 master 之前没有独立验证环境，多人并行开发时会：
- 互相覆盖 dev 环境镜像，相互踩脚
- QA / PM 无法针对单个未发布 feature 做端到端验收
- 出现 bug 时无法稳定复现某个分支的状态

**目标**：给每条 `feature/*` 分支一个独立的 Kubernetes 命名空间环境，分支 push 即部署，分支删除/超期即自动回收资源。

**非目标**：
- 不替换现有 dev/pre/prod 环境
- 不要求每个 feature 环境拥有独立中间件实例（按 §6 决策）
- 不打通生产数据（feature 环境必须使用脱敏 / 隔离的数据集）

## 2. 分支与环境模型

### 2.1 分支命名规范（强制）

| 分支类型 | 命名规则 | Namespace | 镜像 Tag |
|---------|---------|-----------|---------|
| feature | `feature/<name>` | `feat-<name>` | commit short SHA (7 位) |
| release | `release/<x.y>` | 无独立 env，沿用 pre | commit short SHA |
| master + tag | `vX.Y.Z` | 无独立 env，prod | tag 名 |

**`<name>` 规则**：`^[a-z][a-z0-9-]{1,38}[a-z0-9]$`
- 小写字母开头，仅含 `[a-z0-9-]`
- 长度 3-40，不能以 `-` 结尾
- 由 CI workflow 在第一步校验，不合规直接 fail

**为什么 namespace 用 `feat-` 而不是 `feature-`**：
- K8s DNS-1123 标签上限 63 字符，留余量给 helm release / service / pod 后缀
- 与分支名前缀视觉区分，避免日志中混淆

### 2.2 环境拓扑

```
GitHub                                K8s Cluster (内网)
─────────────────                     ─────────────────────────────────
push feature/foo  ──┐                 ┌─ Namespace feat-foo
push feature/bar  ──┼──► CI workflow ─┼─ Namespace feat-bar
push feature/baz  ──┘    │            └─ Namespace feat-baz
                         │
                         ▼ deploy job 派给 self-hosted runner
                  ┌──────────────────┐
                  │ Self-hosted      │
                  │ Runner (K8s pod) │ ── helmfile apply ──► K8s API
                  └──────────────────┘

每个 namespace 内:
  ├── kubedl-controller (deploy)
  ├── backend           (deploy + svc + ingress)
  ├── billing           (deploy)
  └── 共享中间件连接 (见 §6)
```

## 3. CI 流程设计

### 3.1 触发矩阵

| 事件 | 触发的 jobs | VERSION 来源 | 构建镜像 | 部署 |
|------|------------|------------|---------|------|
| push `feature/**` | build + deploy | `${GITHUB_SHA:0:7}` | ✅ | ✅ (helmfile apply) |
| push `release/**` | build | `${GITHUB_SHA:0:7}` | ✅ | ❌ (release 走独立流水线) |
| push tag `v*` | build | `${{ github.ref_name }}` | ✅ | ❌ (prod 走独立流水线) |
| delete `feature/**` | destroy (独立 workflow) | — | ❌ | helmfile destroy + 中间件清理 |
| workflow_dispatch | build | 手动输入 | ✅ | ❌ |

### 3.2 工作流文件

- `.github/workflows/docker-image-ci.yml` —— `build` (公网 runner 构建+推镜像) + `deploy` (内网 self-hosted runner 跑 helmfile apply)
- `.github/workflows/feature-env-destroy.yml` —— 监听 `delete` event，自动 helmfile destroy + 清理中间件
- `.github/workflows/feature-env-cleanup.yml` —— 定时扫描 stale feature 分支并删除 (删除后触发上面的 destroy)
- `.github/workflows/ci.yaml` —— 现有，保留（lint / staticcheck / build test）

### 3.3 镜像构建

复用现有 `Dockerfile.ci` 多次调用 (kubedl-controller / billing / backend)，无变化。镜像仓库 `${DOCKER_REGISTRY}/vcv-dg/<app>:<VERSION>`。

### 3.4 部署执行链路

**网络约束**：ArgoCD-style 工具部署在内网时，**公网 GitHub Actions runner 不可达** K8s API。反方向 K8s → GitHub 是通的。

**解决方案**：在 K8s 集群内以 Deployment 方式部署 **self-hosted GitHub Actions runner**。Runner 进程主动 outbound 连 GitHub 拉 job，需要操作集群时 job 派给 self-hosted runner。

```
        ┌──────────── GitHub-hosted runner (公网) ────────────┐
        │  Job: build                                          │
        │  - go fmt/vet, go build                              │
        │  - docker build && push 到公网镜像仓库               │
        └────────────────────┬─────────────────────────────────┘
                             │ needs: build (传递 VERSION)
                             ▼
        ┌────────── Self-hosted runner pod (内网 K8s) ─────────┐
        │  Job: deploy (runs-on: [self-hosted, internal-net]) │
        │  - actions/checkout AtlasCloudTeam/kubedl-deploy    │
        │  - helmfile -e feature apply                         │
        │      --state-values-set namespace=feat-<name>        │
        │      --state-values-set imageTag=<sha>               │
        │  - kubectl rollout status --timeout=300s             │
        └────────────────────┬─────────────────────────────────┘
                             │
                             ▼
                  K8s feature namespace (feat-<name>)
                  ├── pre-install Hook: DB migration
                  ├── kubedl-controller / backend / billing
                  └── ingress, service, configmap, secret
```

**为什么不用 ArgoCD**：feature env 是 ephemeral 环境，ArgoCD 的核心价值 (drift 检测/声明式 GitOps/UI 审计/自动回滚) 在此场景收益小。直接由 CI 跑 helmfile：
- 组件少一个，OPS 维护负担轻
- 学习成本低 (沿用现有 helmfile 经验，无 ApplicationSet CRD)
- 调试链路短 (CI 日志包含完整部署过程)
- 与"分支即环境"的语义自然契合 (push 即 apply, delete 即 destroy)

**与 prod 不冲突**：prod / pre 环境的部署不在本设计范围。它们可以继续走任何流水线 (ArgoCD / Jenkins / 手动 helmfile)，feature env 是独立闭环。

**Drift 处理**：feature env 不主动检测 drift。如果有人 `kubectl edit` 修改了资源，要么 dev 在下次 push 时被覆盖回去 (helmfile apply)，要么环境被 destroy 时一并清理。这是可接受的取舍。

**周期性对账**：cleanup workflow (每天 cron) 在删除 stale 分支前后会做一次：列出 K8s 中所有 `feat-*` namespace，比对 GitHub 中的 `feature/*` 分支，发现 namespace 存在但分支不存在的"孤儿环境"直接清理。这层兜底处理 CI workflow 因故没跑成功的边角场景。

## 4. GitOps 仓库 (`kubedl-deploy`) 设计

### 4.1 为什么部署配置独立成仓

| 维度 | 同一仓库 (kubedl 仓内 cicd/helm/) | 独立仓 (kubedl-deploy) (推荐) |
|------|----------------------------|----------------------------|
| 改 chart + 改代码 | 同 PR | 双 PR |
| 部署版本审计 | 和代码混在一起 | 独立 git history |
| 权限分离 | 同一团队 | dev 不需 deploy 仓写权限 |
| Hotfix 部署不重 build | 难 | 易 (改 values 即可重新 apply) |

选独立仓。`kubedl` 仓只放应用代码，`kubedl-deploy` 仓放部署配置。

### 4.2 目录结构

```
kubedl-deploy/
├── helmfile.yaml                     # 入口, 定义 environments + releases
├── environments/
│   ├── feature.yaml.gotmpl           # feature env 通用 values (注入 namespace/imageTag)
│   ├── dev.yaml
│   ├── pre.yaml
│   └── prod.yaml
├── charts/
│   └── kubedl/                       # 应用 chart (从 kubedl 仓 cicd/helm/ 迁过来)
│       ├── Chart.yaml
│       ├── values.yaml
│       └── templates/
│           ├── _helpers.tpl
│           ├── kubedl-controller-deployment.yaml
│           ├── backend-deployment.yaml
│           ├── billing-deployment.yaml
│           ├── svc.yaml
│           ├── ingress.yaml
│           ├── rbac.yaml
│           ├── migration-job.yaml    # pre-install Hook
│           └── service-monitor.yaml
└── README.md
```

### 4.3 helmfile.yaml 核心要点

```yaml
environments:
  feature:
    values:
      - environments/feature.yaml.gotmpl   # 注入 namespace, imageTag, featureName
  dev:
    values: [environments/dev.yaml]
  # ...

releases:
  - name: kubedl
    namespace: '{{ .Values.namespace }}'   # feature: feat-<name>, dev/pre/prod: 各自固定值
    chart: ./charts/kubedl
    createNamespace: true
    values:
      - imageTag: '{{ .Values.imageTag }}'
      - envs:
          MYSQL_DB_NAME: '{{ .Values.mysqlDbName | default "kubedl" }}'
```

### 4.4 行为对照表 (CI 视角)

| 事件 | CI 行为 | 用户感知 |
|------|---------|---------|
| 新建 `feature/foo` 分支并 push | build → deploy job (helmfile apply, createNamespace 自动建 ns) | 镜像构建完 (~5min) + helmfile apply (~30s) 后环境 ready |
| `feature/foo` 后续 push | build → deploy (helmfile apply 触发 helm upgrade) | 镜像构建完 + helmfile diff/apply (~30s) 后 pod 滚动 |
| 删除 `feature/foo` 分支 (PR merge 勾选 delete / git push --delete) | feature-env-destroy.yml 触发: helmfile destroy + delete namespace + 清理共享中间件 | ~1 分钟内环境消失 |
| 7 天未活动 | feature-env-cleanup.yml cron 触发 → 删分支 → 同上一行 | 同上 |

## 5. 清理机制

### 5.1 主动清理：`feature-env-cleanup.yml`

- Cron：每天 UTC 02:00（北京 10:00）
- 条件：feature 分支最后 commit 超过 **7 天** AND 无 open PR
- 动作：`gh api -X DELETE repos/.../git/refs/heads/<branch>`
- 支持 `workflow_dispatch` + `dry_run` 输入参数用于调试

### 5.2 被动清理：分支删除即触发

任何方式删分支（PR merge 选 "Delete branch"、手动删、cleanup workflow 删）都触发 GitHub `delete` event，由 `feature-env-destroy.yml` 统一处理：

```
git push --delete  ─┐
PR merge w/ delete ─┼─► GitHub branch deleted
cleanup workflow   ─┘             │
                                  ▼ GitHub fires `delete` event
                       feature-env-destroy.yml
                                  │ runs-on: self-hosted (内网)
                                  ▼
                       helmfile destroy   # uninstall helm releases
                                  │
                                  ▼
                       kubectl delete namespace feat-<name>
                                  │
                                  ▼
                       Cleanup 共享中间件 (DROP DATABASE, Redis 前缀 key, MQ topic)
```

### 5.3 孤儿环境兜底对账

`feature-env-cleanup.yml` 每天 cron 跑完删除 stale 分支后，额外做一次反向对账：

```
list namespaces matching feat-*    → set A
list branches matching feature/*   → set B (映射成 feat-<name>)
delete (A - B)                      → 这些是孤儿环境 (CI workflow 漏跑导致)
```

正常路径下 A=B，对账应当无操作。一旦 destroy workflow 因 GitHub 抖动 / runner 故障没跑成功，下次 cron 会兜底清理。

### 5.4 豁免规则

- 有 open PR 的分支：豁免，不论 commit 年龄
- 已 merge 但仍存在的分支：不豁免，照样清理（一般 PR merge 时分支已被删除，残留属于用户主动保留）

## 6. 中间件与依赖服务 ⚠️ 待决策

每个 feature 环境不只有 kubedl 自身的 3 个组件，还依赖一系列中间件。中间件策略**直接决定方案的资源开销和复杂度**。

### 6.1 已识别的中间件

| 服务 | 用途 | 现状 | 备注 |
|------|------|------|------|
| MySQL | kubedl 元数据存储 | dev 用外置 `192.168.100.190:3306/kubedl` | **TODO 确认** |
| Redis | (待确认是否使用) | - | TODO |
| 对象存储 (OSS/MinIO/S3) | 训练数据 / artifact | (待确认) | TODO |
| 消息队列 (Kafka/NATS/RabbitMQ) | 异步任务 | (待确认) | TODO |
| 其他 | ? | ? | TODO |

> 👉 **请补充完整这张表**：feature 环境完整跑起来需要哪些中间件 / 外部依赖？

### 6.2 隔离策略选项

| 策略 | 隔离强度 | 资源开销 | 数据初始化 | 适用场景 |
|------|---------|---------|-----------|---------|
| A. 每个 env 独立中间件实例 | 最强 | 高（每分支多 1-2 GB 内存） | helm 部署 + initContainer 跑 migration + seed | 涉及破坏性 schema 改动、需要并发跑迁移测试 |
| B. 共享中间件 + 逻辑隔离 (推荐) | 中 | 低 | 共享集群，CI 创建 `kubedl_feat_<name>` DB / 前缀 key | 大多数 feature 验证 |
| C. 混合：有状态独立 + 无状态共享 | 中高 | 中 | 部分服务 helm 部署，部分指向共享 | 对象存储用共享 bucket+prefix，DB 独立 |

**建议 B**（共享 + 逻辑隔离）：
- MySQL：共享一台 dev MySQL，每个 feature env 自动建一个 DB（`kubedl_feat_<name>`），Job 跑 schema migration + 可选 seed
- Redis：共享，所有 key 前缀 `feat-<name>:`
- 对象存储：共享 bucket，前缀 `feat-<name>/`
- 消息队列：共享集群，每个 env 一个独立 topic / queue 前缀

### 6.3 数据初始化

不管选哪种策略，每个新 feature 环境拉起时需要执行：
1. **Schema migration**：跑 `tools/migration` 命令，把 DB 初始化到当前分支对应的 schema
2. **种子数据 (可选)**：插入测试账号、测试用 model、测试用 job 模板等
3. **Bucket / Topic 创建** (策略 B/C)：CI 或 init Job 调云厂商 API

实现方式：在 helm chart 里加 `pre-install` / `pre-sync` Hook Job，镜像复用 `tools/migration` 二进制。

> 👉 **请确认**：seed 数据从哪里来？是否需要 dump dev 环境的某些表？

### 6.4 销毁时的数据清理

环境销毁（namespace 删除）时由 `feature-env-destroy.yml` 处理：
- 策略 A：随 namespace 一起删（StatefulSet PVC 需手动配 reclaim policy）
- 策略 B/C：destroy workflow 末尾跑 `DROP DATABASE` / Redis `SCAN+DEL` / MQ topic delete

> 👉 **请决策**：销毁时 DB 数据保留还是删除？保留有助于事后排查，但占空间。

## 7. 权限与 Secret

### 7.1 GitHub 仓库 Secret (kubedl 仓)

| 名称 | 用途 | 创建方 |
|------|------|--------|
| `DOCKER_USERNAME` / `DOCKER_PASSWORD` | 镜像仓库凭据 | 已有 |
| `DEPLOY_REPO_TOKEN` | CI 在 self-hosted runner 上 checkout `kubedl-deploy` 仓库用 | fine-grained PAT, scope 仅 `kubedl-deploy`, `contents: read` |
| `SHARED_MYSQL_USER` / `SHARED_MYSQL_PASSWORD` | destroy workflow drop database 用 | DBA 提供 |
| `GITHUB_TOKEN` | cleanup workflow 用，默认注入 | 无需创建 |

### 7.2 GitHub 仓库 Vars (kubedl 仓)

| 名称 | 用途 |
|------|------|
| `SHARED_MYSQL_HOST` | destroy workflow 连共享 DB |
| `DOCKER_REGISTRY` / `GO_VERSION` | 已有 |

### 7.3 Self-hosted Runner Pod 权限

Runner pod 通过 ServiceAccount 拿 K8s 权限（runner Deployment 部署在 `github-runners` namespace）。所需 ClusterRole：

```yaml
rules:
  - apiGroups: [""]
    resources: [namespaces, configmaps, secrets, services, serviceaccounts, persistentvolumeclaims]
    verbs: ["*"]
  - apiGroups: [apps]
    resources: [deployments, statefulsets, daemonsets]
    verbs: ["*"]
  - apiGroups: [batch]
    resources: [jobs, cronjobs]
    verbs: ["*"]
  - apiGroups: [networking.k8s.io]
    resources: [ingresses, networkpolicies]
    verbs: ["*"]
  - apiGroups: [rbac.authorization.k8s.io]
    resources: [roles, rolebindings]
    verbs: ["*"]
```

⚠️ Runner 权限大，**必须限制到 `feat-*` namespace** (用 Role 而不是 ClusterRole) 或对接 OPA/Kyverno 策略。详见实施计划 P1。

### 7.4 最小权限原则

- `DEPLOY_REPO_TOKEN`: scope 仅 `kubedl-deploy`, 只读
- runner pod ServiceAccount: 限制到 `feat-*` namespace 通配符
- runner 注册用的 GitHub PAT (registration token): scope 仅 `kubedl` repo, runner 注册权限
- cleanup workflow 的 `GITHUB_TOKEN` 已限制为 `contents: write` + `pull-requests: read`

## 8. Rollout 计划

| 阶段 | 内容 | 验收 |
|------|------|------|
| P0 | 内网部署 self-hosted runner Deployment (2 replicas), 配 ServiceAccount + RBAC, 注册到 kubedl repo | GitHub Settings → Runners 列表能看到 2 个在线 runner |
| P1 | GitOps 仓库 `kubedl-deploy` 建库, 迁移 helm chart 到多组件, 写 helmfile.yaml + environments/feature.yaml.gotmpl | `helmfile -e feature --state-values-set namespace=feat-test apply` 在本地 (mock K8s) 渲染通过 |
| P2 | 改造 `docker-image-ci.yml` (已完成), 新增 `feature-env-destroy.yml` (已完成) | 推一条 `feature/test-pipeline` 分支, 5-6min 后 env ready |
| P3 | 中间件初始化 / 清理逻辑 (helm pre-install Hook + destroy workflow 中间件清理 step) | 双 env 并发验证, 互不影响 |
| P4 | 上线 `feature-env-cleanup.yml`, 先 `dry_run=true` 跑一周 | log 列出符合条件的分支但不删 |
| P5 | cleanup workflow 切换 `dry_run=false`, 配监控告警 | 第一次实际清理 |

## 9. 监控与故障处理

### 9.1 监控点

- Self-hosted runner pod 不可用 (`kubectl -n github-runners get deploy/kubedl-runner`) → 告警 (runner 全挂会卡住所有 feature env 部署)
- `docker-image-ci.yml` deploy job 失败 → workflow 通知
- `feature-env-destroy.yml` 失败 → workflow 通知 (孤儿环境会在 cleanup 兜底)
- Feature env 总数超过 N (建议 20) → 容量预警 (`kubectl get ns | grep -c feat-`)
- 共享 MySQL `kubedl_feat_*` 库数量异常上升 → DBA 告警 (destroy 没跑成功)

### 9.2 常见故障

| 现象 | 原因 | 处理 |
|------|------|------|
| deploy job 卡 `Waiting for a runner` | self-hosted runner 全挂或 label 不匹配 | `kubectl -n github-runners get pods`; 重启 deploy/kubedl-runner |
| `helmfile apply` 报 `forbidden` | runner pod RBAC 不够 | 检查 ClusterRole/RoleBinding, 必要时补权限 |
| Pod ImagePullBackOff | 镜像没推上去 / tag 拼接错 / pull secret 缺失 | 看 build job 日志确认 push 成功; `kubectl describe pod` 看具体错 |
| 分支删了但 namespace 还在 | destroy workflow 失败 / GitHub delete event 没送达 | 看 destroy workflow 日志; 手动触发 `workflow_dispatch -f branch=feature/xxx`; cleanup workflow 第二天会兜底 |
| Migration Job 失败导致整个部署失败 | DB 凭据错 / migration 不幂等 / schema 冲突 | `kubectl logs job/...-migrate`; 修后 push 新 commit 重跑 |
| cleanup workflow 误删了活跃分支 | 时钟错乱 / open PR 状态 API 限流 | 看 workflow log; 分支可从 reflog 恢复; destroy 已跑则需 `git push` 重建 |

## 10. 待决策项汇总

1. **§6.1** 完整的中间件清单（已确认 MySQL + Redis + MQ；具体 MQ 实现待定）
2. **§6.2** 隔离策略：A / B / C，**默认推荐 B**
3. **§6.3** 种子数据来源
4. **§6.4** 销毁时数据保留 vs 删除
5. **§4** GitOps 仓库名是否就叫 `kubedl-deploy`？
6. **§5.1** Cron 时间是否合适（UTC 02:00 = 北京 10:00）

填完这 6 项后这份方案就可以从 draft 转为 final。
