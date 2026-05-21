# Feature 环境实施计划

> 配套文档：
> - 设计：`docs/design/feature-env.md`
> - 开发流程：`docs/dev-workflow.md`
>
> 本文档把设计落地拆解成可执行任务清单。每个任务标注 owner / 输入依赖 / 交付物 / 验收标准。
> 最后更新：2026-05-20

## 0. 角色与符号约定

| 角色 | 缩写 | 职责范围 |
|------|------|---------|
| 后端开发 | **DEV** | kubedl 仓库代码、migration、helm chart 调整 |
| DevOps | **OPS** | GitHub secrets、K8s 集群、self-hosted runner、镜像仓库 |
| DBA / 中间件 | **DBA** | 共享 MySQL/Redis/MQ 上的账号、配额、清理脚本 |

任务状态：`☐ 未开始` / `🚧 进行中` / `✅ 已完成` / `⏸ 推迟` / `⛔ 不适用`

## 1. 全景依赖图

```
                ┌──────────────────────────────────────┐
                │ P0 前置: Self-hosted Runner + Secrets│
                └─────────────────┬────────────────────┘
                                  │
            ┌─────────────────────┼─────────────────────┐
            ▼                     ▼                     ▼
 ┌──────────────────┐  ┌──────────────────┐  ┌──────────────────┐
 │ P1 应用代码仓    │  │ P1 GitOps 仓库   │  │ P1 共享中间件    │
 │ (kubedl)         │  │ (kubedl-deploy)  │  │ 改造             │
 │ - chart 多组件   │  │ - helmfile.yaml  │  │ - MySQL 账号     │
 │ - migration 幂等 │  │ - environments/  │  │ - Redis ACL      │
 └────────┬─────────┘  └────────┬─────────┘  └────────┬─────────┘
          │                     │                     │
          └─────────────────────┼─────────────────────┘
                                ▼
                  ┌─────────────────────────────┐
                  │  P2 端到端联调验收           │
                  └───────────────┬─────────────┘
                                  │
                                  ▼
                  ┌─────────────────────────────┐
                  │  P3 监控告警 + 全量切换      │
                  └─────────────────────────────┘
```

---

## P0. 前置基础设施

> **架构**：CI 拆 build (GitHub-hosted runner, 公网) + deploy (self-hosted runner, 内网) 两个 job。  
> deploy job 跑 `helmfile apply` 直接操作内网 K8s，不依赖 ArgoCD。设计文档 §3.4 详述。

### P0.1 ☐ 创建 self-hosted runner 注册用 GitHub PAT — **OPS**
**做什么**：
- 用 `atlascloud-bot` 或类似机器人账号生成 fine-grained PAT
- 权限：`Administration: Read and write`（runner 注册需要），scope 限定 `AtlasCloudTeam/kubedl` 仓库
- 把 token 临时保存，用于 P0.2 部署 runner 时注入

**注意**：
- runner 镜像 (`myoung34/github-runner` 或 actions/runner 官方) 启动时会拿这个 PAT 调 `/repos/<owner>/<repo>/actions/runners/registration-token` 换取一次性 registration token，然后 runner 进程实际用的是 registration token，不是 PAT 本身
- token 90 天过期，但 runner 一旦注册成功就不再用 PAT；除非需要重新注册（pod 重启），所以日历提醒不那么紧
- 一份 PAT 可以注册多个 runner

---

### P0.2 ☐ 部署 self-hosted GitHub Actions Runner Deployment — **OPS**

**做什么**：在内网 K8s 集群部署 2 副本的 runner pod，带 ServiceAccount 拿 K8s 权限直接跑 helmfile。

**Step 1: 创建 namespace 和 ServiceAccount**

```bash
kubectl create namespace github-runners

cat <<'EOF' | kubectl apply -f -
apiVersion: v1
kind: ServiceAccount
metadata:
  name: kubedl-runner
  namespace: github-runners
---
# ClusterRole: 仅授权 runner 操作 feat-* namespace 内的资源
# 因为 namespace 名是动态的, 用 ClusterRole + RoleBinding 不够 (RoleBinding 需要预先列出 ns)
# 妥协: 给一个范围较大的 ClusterRole, 用 ValidatingAdmissionWebhook 或 Kyverno 限制 ns 前缀
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: kubedl-runner
rules:
  - apiGroups: [""]
    resources: [namespaces]
    verbs: [create, get, list, watch, delete]
  - apiGroups: [""]
    resources: [configmaps, secrets, services, serviceaccounts, persistentvolumeclaims, pods, pods/log]
    verbs: ["*"]
  - apiGroups: [apps]
    resources: [deployments, statefulsets, daemonsets, replicasets]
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
  - apiGroups: [autoscaling]
    resources: [horizontalpodautoscalers]
    verbs: ["*"]
  - apiGroups: [policy]
    resources: [poddisruptionbudgets]
    verbs: ["*"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: kubedl-runner
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: kubedl-runner
subjects:
  - kind: ServiceAccount
    name: kubedl-runner
    namespace: github-runners
EOF
```

**Step 2: 创建 PAT secret**

```bash
kubectl create secret generic github-runner-pat \
  -n github-runners \
  --from-literal=GITHUB_PAT=<P0.1 生成的 PAT>
```

**Step 3: 部署 Runner Deployment**

```bash
cat <<'EOF' | kubectl apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: kubedl-runner
  namespace: github-runners
spec:
  replicas: 2
  selector:
    matchLabels: { app: kubedl-runner }
  template:
    metadata:
      labels: { app: kubedl-runner }
    spec:
      serviceAccountName: kubedl-runner
      containers:
        - name: runner
          image: myoung34/github-runner:latest
          imagePullPolicy: Always
          env:
            - name: REPO_URL
              value: https://github.com/AtlasCloudTeam/kubedl
            - name: RUNNER_NAME_PREFIX
              value: kubedl
            - name: RUNNER_SCOPE
              value: repo
            - name: LABELS
              value: self-hosted,internal-net
            - name: EPHEMERAL    # 一次性 runner: 跑完一个 job 自动退出, K8s 重新拉起
              value: "true"
            - name: DISABLE_AUTO_UPDATE
              value: "true"
            - name: ACCESS_TOKEN
              valueFrom:
                secretKeyRef:
                  name: github-runner-pat
                  key: GITHUB_PAT
          resources:
            requests: { cpu: 200m, memory: 500Mi }
            limits: { cpu: 1, memory: 1Gi }
          volumeMounts:
            - { name: work, mountPath: /actions-runner/_work }
            - { name: docker-sock, mountPath: /var/run/docker.sock }
      volumes:
        - { name: work, emptyDir: {} }
        - { name: docker-sock, hostPath: { path: /var/run/docker.sock } }   # 可选, 不需要本地 docker 时去掉
EOF
```

**验收**：
1. `kubectl -n github-runners get pods` 看到 2 个 Running pod
2. GitHub repo Settings → Actions → Runners 列表能看到 2 个 `kubedl-xxx` runner 状态 `Idle`
3. 测试一个 dummy workflow：
   ```yaml
   # .github/workflows/test-runner.yml (临时, 验证完删)
   on: workflow_dispatch
   jobs:
     test:
       runs-on: [self-hosted, internal-net]
       steps:
         - run: |
             kubectl get nodes
             helm version
             helmfile --version
   ```
   手动触发 → 应能跑通

**注意事项**：
- `EPHEMERAL: true` 保证每个 job 跑在干净 pod 里，跑完即销毁，避免状态泄漏。但需要 K8s 能快速重新拉起（拉镜像快 + node 上有缓存）
- `myoung34/github-runner` 默认装了 docker / kubectl / helm。**没装 helmfile**，需要自定义镜像加上：
  ```dockerfile
  FROM myoung34/github-runner:latest
  RUN curl -L https://github.com/helmfile/helmfile/releases/.../helmfile_linux_amd64.tar.gz | tar xz -C /usr/local/bin
  RUN curl -L https://dl.k8s.io/release/.../kubectl -o /usr/local/bin/kubectl && chmod +x /usr/local/bin/kubectl  # 如果基础镜像没装
  ```
- 自建镜像推到你们私有 registry，runner Deployment 改成用这个镜像
- 安全：runner 跑在内网 K8s 里有完整 RBAC 权限，**不要把这个 self-hosted runner 用于 public repo** —— 任何 PR 的代码改动都会在 runner 上执行
- 限制：runner 只能给 `AtlasCloudTeam/kubedl` 仓库用。不要复用给其他仓库

---

### P0.3 ☐ 配 GitHub Secrets 和 Vars — **OPS**

在 `https://github.com/AtlasCloudTeam/kubedl/settings/secrets/actions`：

| 类型 | 名称 | 值 | 用途 |
|------|------|-----|------|
| Secret | `DEPLOY_REPO_TOKEN` | fine-grained PAT, scope `kubedl-deploy`, `contents: read` | CI deploy job checkout kubedl-deploy 仓库 |
| Secret | `SHARED_MYSQL_USER` | DBA 提供 | destroy workflow drop database |
| Secret | `SHARED_MYSQL_PASSWORD` | DBA 提供 | 同上 |
| Var | `SHARED_MYSQL_HOST` | 共享 DB IP/域名 | destroy workflow 连库 |
| Secret | `DOCKER_USERNAME` / `DOCKER_PASSWORD` | 已有 | 镜像仓库 push |
| Var | `DOCKER_REGISTRY` / `GO_VERSION` | 已有 | — |

**验收**：手动触发 `docker-image-ci.yml` workflow_dispatch，CI 不报 secret 缺失

---

## P1. 应用代码仓改造 (kubedl)

### P1.1 ✅ CI workflow 改造 — **DEV (已完成)**

**已交付**：
- `.github/workflows/docker-image-ci.yml`：build job (公网 runner) + deploy job (self-hosted runner 跑 helmfile apply)
- `.github/workflows/feature-env-destroy.yml`：监听 GitHub `delete` event 自动 helmfile destroy + 清理共享中间件
- `.github/workflows/feature-env-cleanup.yml`：每日 cron 清理 stale feature 分支

**验收**（依赖 P0/P1 其他任务完成后才能跑通端到端）：
- [ ] 推一条 `feature/Foo` (大写)，CI 在分支名校验那一步 fail
- [ ] 推一条 tag `v0.0.0-test`，VERSION 取到 tag 名而非 SHA
- [ ] 推一条 `feature/test-pipeline` 分支，5-6 min 内 feat-test-pipeline namespace ready

---

### P1.2 ☐ Helm Chart 多组件化改造 — **DEV**

**做什么**：当前 `cicd/helm/` 只有 backend 一个 deployment，需要扩成 3 个组件 + 中间件 Hook。改完后这个 chart 整体迁到 `kubedl-deploy` 仓库（P1bis.1）。

具体改动：
1. **拆 deployment 模板**：
   - `templates/_helpers.tpl`（抽公共 labels / serviceAccount / image 拼接）
   - `templates/kubedl-controller-deployment.yaml`
   - `templates/backend-deployment.yaml`（+ svc + ingress 保留）
   - `templates/billing-deployment.yaml`

2. **去掉 nodeAffinity 硬编码** (`mt: infra`)：改成 values 可配，feature env values 留空

3. **支持 namespace 参数化**：chart 不再硬绑 namespace，由 helmfile `--state-values-set namespace=feat-xxx` 注入到 `Release.Namespace`。删除 `templates/*.yaml` 里所有 `namespace: {{ .Values.nameSpace }}`，让 helm 用 `Release.Namespace`。

4. **加 pre-install Hook Job 跑 DB migration**：
   ```yaml
   # templates/migration-job.yaml
   apiVersion: batch/v1
   kind: Job
   metadata:
     name: {{ include "kubedl.fullname" . }}-migrate-{{ .Values.imageTag | trunc 8 }}
     annotations:
       "helm.sh/hook": pre-install,pre-upgrade
       "helm.sh/hook-delete-policy": before-hook-creation,hook-succeeded
       "helm.sh/hook-weight": "-5"
   spec:
     backoffLimit: 2
     template:
       spec:
         restartPolicy: Never
         containers:
         - name: migrate
           image: '{{ .Values.imageName.backend }}:{{ .Values.imageTag }}'
           command: ["/backend", "migrate", "up"]
           envFrom:
             - secretRef:
                 name: {{ include "kubedl.fullname" . }}-db
   ```

**注意**：
- 当前 chart 用 `imageTag` 单数，新方案 3 个镜像同 tag，沿用 `imageTag` 即可
- pre-install Hook 失败会阻断部署，需要 migration 工具支持幂等（见 P1.3）
- **destroy 时清理共享中间件改在 `feature-env-destroy.yml` workflow 里跑** (不再用 helm post-delete Hook)，因为 helm Hook 在 helm uninstall 时跑，依赖容器镜像可用，不如直接在 workflow 里跑 `mysql -e "DROP DATABASE"` 简单可靠

**交付**：PR 合入 master 的新 helm chart

**验收**：
```bash
helm template kubedl ./cicd/helm \
  --namespace feat-test \
  --set imageTag=abc1234 \
  --set imageName.backend=registry.example.com/vcv-dg/backend \
  | grep -E "kind: (Deployment|Job)" | wc -l
# 期望 4 (3 deploy + 1 migrate job)
```

---

### P1.3 ☐ Migration 工具 idempotent 化 — **DEV**

**做什么**：检查/补全 `tools/migration/main.go`：
- `migrate up` 可重复执行（已 apply 的 migration 跳过）
- 数据库不存在时自动创建（或单独 `bootstrap` 子命令）
- 支持 `--db-name` 参数；如未传则从 env `MYSQL_DB_NAME` 读

**注意**：
- 旧版本可能没 `schema_migrations` 跟踪表，需要补上
- bootstrap 阶段需要更高权限账号（能 CREATE DATABASE），普通运行账号只需 DML
- 建议封到 backend 二进制的 `migrate` 子命令而不是独立工具，减少镜像构建数量

**交付**：`backend migrate {bootstrap,up,down}` 子命令

**验收**：
```bash
# 干净 MySQL 上跑
MYSQL_HOST=... MYSQL_USER=... MYSQL_PASSWORD=... \
  ./backend migrate bootstrap --db-name kubedl_feat_test
./backend migrate up --db-name kubedl_feat_test
./backend migrate up --db-name kubedl_feat_test  # 重跑无副作用
```

---

## P1bis. GitOps 仓库建设 (kubedl-deploy)

### P1bis.1 ☐ 创建仓库 — **OPS**

在 `AtlasCloudTeam` org 下建仓 `kubedl-deploy`，权限：
- DEV team 写入权限
- self-hosted runner 用 `DEPLOY_REPO_TOKEN` (P0.3) 只读

**目录结构**：
```
kubedl-deploy/
├── README.md
├── helmfile.yaml                       # 入口
├── environments/
│   ├── feature.yaml.gotmpl             # feature env 通用 values 模板
│   ├── dev.yaml                        # (可选, 现有 dev 环境迁过来)
│   ├── pre.yaml
│   └── prod.yaml
└── charts/
    └── kubedl/                         # 从 kubedl 仓库 cicd/helm/ 迁过来
        ├── Chart.yaml
        ├── values.yaml
        └── templates/
```

**验收**：DEV team 成员能 clone + push

---

### P1bis.2 ☐ 写 helmfile.yaml 和 environments — **DEV**

`helmfile.yaml`:
```yaml
# 接受外部注入的 state values: namespace, imageTag, featureName
environments:
  feature:
    values:
      - environments/feature.yaml.gotmpl

  dev:
    values: [environments/dev.yaml]

  pre:
    values: [environments/pre.yaml]

  prod:
    values: [environments/prod.yaml]

---
releases:
  - name: kubedl
    namespace: '{{ .Values.namespace }}'
    chart: ./charts/kubedl
    createNamespace: true
    values:
      - imageTag: '{{ .Values.imageTag }}'
      - imageName:
          backend: '{{ .Values.registry }}/vcv-dg/backend'
          controller: '{{ .Values.registry }}/vcv-dg/kubedl-controller'
          billing: '{{ .Values.registry }}/vcv-dg/billing'
      - envs:
          MYSQL_HOST: '{{ .Values.mysql.host }}'
          MYSQL_DB_NAME: '{{ .Values.mysql.dbName }}'
          REDIS_HOST: '{{ .Values.redis.host }}'
          REDIS_PREFIX: '{{ .Values.redis.prefix }}'
      - ingress:
          enabled: '{{ .Values.ingress.enabled }}'
          host: '{{ .Values.ingress.host }}'
```

`environments/feature.yaml.gotmpl`:
```yaml
# 这些字段会用 CI 通过 --state-values-set 覆盖, 这里设默认值
namespace: '{{ requiredEnv "NAMESPACE" }}'            # 兜底, helmfile -e 时通常已经 --set
imageTag: '{{ requiredEnv "IMAGE_TAG" }}'
featureName: '{{ requiredEnv "FEATURE_NAME" }}'

registry: registry.example.com    # 你们的镜像仓库

mysql:
  host: shared-mysql.infra.svc.cluster.local
  # MySQL DB 名: feat 分支名 - 换成 _ (DB 名不能含 -)
  dbName: 'kubedl_feat_{{ .Values.featureName | replace "-" "_" }}'

redis:
  host: shared-redis.infra.svc.cluster.local
  prefix: 'feat-{{ .Values.featureName }}:'

ingress:
  enabled: true
  host: '{{ .Values.namespace }}.feat.example.com'
```

**注意**：
- `helmfile -e feature --state-values-set namespace=feat-foo,imageTag=abc,featureName=foo apply` 是 CI 实际跑的命令
- `replace "-" "_"` 处理 `feat-multi-word` → DB 名 `kubedl_feat_multi_word`

**验收**：本地用 fake values 跑通：
```bash
helmfile -e feature \
  --state-values-set namespace=feat-test \
  --state-values-set imageTag=abc1234 \
  --state-values-set featureName=test \
  template > /tmp/out.yaml
# 检查 /tmp/out.yaml 含 3 个 Deployment + 1 个 Job
grep -E "^kind:" /tmp/out.yaml | sort | uniq -c
```

---

## P1ter. 共享中间件改造

### P1ter.1 ☐ MySQL 账号 — **DBA**

在共享 MySQL 上建权限受限账号：
```sql
CREATE USER 'kubedl_feat'@'%' IDENTIFIED BY '<strong-pass>';
GRANT ALL PRIVILEGES ON `kubedl\_feat\_%`.* TO 'kubedl_feat'@'%';
GRANT CREATE, DROP ON *.* TO 'kubedl_feat'@'%';
FLUSH PRIVILEGES;
```

**交付**：账号凭据交 OPS 存为 `SHARED_MYSQL_USER` / `SHARED_MYSQL_PASSWORD` GitHub Secret（P0.3）

**验收**：
```bash
mysql -h <host> -u kubedl_feat -p
> CREATE DATABASE kubedl_feat_test;       -- 应成功
> CREATE DATABASE kubedl_other;           -- 应失败
> SHOW DATABASES;                          -- 应只看到 kubedl_feat_*
```

> ⚠️ **依赖**：等待设计文档 §6.2 决策。如果选 A（每 env 独立 DB 实例），本步骤略过

---

### P1ter.2 ☐ Redis ACL — **DBA**

(策略 B/C 适用) Redis 6+ ACL：
```bash
ACL SETUSER kubedl_feat on >password ~feat-*:* +@all -flushall -flushdb
```

**验收**：
```bash
redis-cli -u redis://kubedl_feat:pass@host
> SET feat-test:k v   # OK
> SET other:k v       # NOPERM
> FLUSHALL            # NOPERM
```

---

### P1ter.3 ☐ MQ topic 命名约定 — **DBA**

(具体看实际用的 MQ，等用户提供)
- Kafka：topic 名 `feat-<name>.<orig-topic>`，由 backend 启动时按 prefix 创建
- NATS：JetStream stream 命名同上
- 自动创建：由 backend 启动逻辑负责，destroy workflow 负责清理

---

## P2. 端到端联调验收

### P2.1 ☐ 首次 feature 环境创建 — **DEV**

```bash
git checkout -b feature/test-pipeline
git push -u origin feature/test-pipeline
```

**预期**（端到端 ~5-6 分钟）：
1. CI build job (公网 runner) ~3-5 min 推完 3 镜像
2. CI deploy job (self-hosted runner) ~30s:
   - checkout kubedl-deploy
   - `helmfile apply` 创建 namespace `feat-test-pipeline`
   - pre-install Job 跑 migration 创建 DB
   - 3 个 Deployment Ready
   - rollout status 全绿
3. 末尾 step 打印 ingress URL，可访问 `/api/v1/health` 返回 200

**故障排查表**：

| 卡在哪 | 看哪 |
|--------|------|
| build job fail 在 lint | `go fmt/vet` 报错信息 |
| build job fail 在 push image | docker registry 凭据是否对、网络通否 |
| deploy job 卡 `Waiting for a runner` | `kubectl -n github-runners get pods` 看 runner 是否在线 |
| deploy job `helmfile apply` forbidden | ServiceAccount RBAC 不够，看 P0.2 步骤 |
| Migration Job 失败 | `kubectl logs -n feat-test-pipeline job/...-migrate` |
| Pod ImagePullBackOff | namespace 是否有 image pull secret（如果镜像仓库需要认证） |

---

### P2.2 ☐ 迭代 push 验证 — **DEV**
```bash
git commit --allow-empty -m "trigger iteration"
git push
```

**预期**：5-6 min 后 pod 滚动到新 imageTag。`concurrency.cancel-in-progress: true` 保证连续多次 push 只跑最新一次。

---

### P2.3 ☐ 分支删除级联清理 — **DEV/OPS**
```bash
git push origin --delete feature/test-pipeline
```

**预期**：
- `feature-env-destroy.yml` 由 `delete` event 立即触发
- ~1-2 min 后 namespace 不存在，DB `kubedl_feat_test_pipeline` 被 drop
```bash
kubectl get ns | grep feat-test-pipeline                # 应为空
mysql -h <host> -e "SHOW DATABASES" | grep test_pipeline  # 应为空
```

---

### P2.4 ☐ Cleanup workflow dry_run — **OPS**
```bash
gh workflow run feature-env-cleanup.yml -f dry_run=true
gh run watch
```
**预期**：log 列出符合"7 天 + 无 open PR"的分支，但不删。在 `dry_run=true` 跑一周确认无误后切 `false`。

---

### P2.5 ☐ 双 env 并发互不影响 — **DEV**
```bash
# 两条分支并发
git checkout -b feature/conc-a && git push
git checkout -b feature/conc-b && git push
```
**预期**：两个 deploy job 并发跑（self-hosted runner 2 副本支撑），两环境互不影响。在 env-a 里写数据，env-b 查不到。

---

### P2.6 ☐ Runner 故障演练 — **OPS**
```bash
kubectl -n github-runners scale deployment kubedl-runner --replicas=0
# 推一条 feature 分支
# 预期: deploy job 卡 "Waiting for a runner", 不部署
kubectl -n github-runners scale deployment kubedl-runner --replicas=2
# 等 runner 重新注册, deploy job 自动续上
```

---

## P3. 监控告警 + 收尾

### P3.1 ☐ Runner 健康监控 — **OPS**
- Prometheus 抓 K8s metrics：`up{namespace="github-runners",pod=~"kubedl-runner.+"}` < 2 持续 5min → 告警
- GitHub Actions metrics（如果有 OSS exporter）：在线 runner 数 < 2 → 告警

### P3.2 ☐ Workflow 失败告警 — **OPS**
- `docker-image-ci.yml` deploy job 失败 → 飞书 / Slack #kubedl-alert
- `feature-env-destroy.yml` 失败 → 同上（孤儿环境会在 cleanup 兜底）

### P3.3 ☐ Feature env 容量监控 — **OPS**
- `kubectl get ns -l type=feature | wc -l` > 20 → 告警

### P3.4 ☐ 中间件容量监控 — **DBA**
- MySQL：`kubedl_feat_*` 库数 + 总磁盘占用
- Redis：`feat-*` 前缀 key 数 + 内存

### P3.5 ☐ Runbook 编写 — **OPS**
- Confluence 写故障处理 runbook
- 至少覆盖：runner 全挂、helmfile apply 失败、destroy 失败孤儿 ns、PAT 过期、共享中间件磁盘满

### P3.6 ☐ 团队培训 — **DEV lead**
- 同步 `docs/dev-workflow.md` 关键内容
- 强调共享中间件红线（不 FLUSHALL、不破坏性 schema 改动）

### P3.7 ☐ 全量切换 — **DEV lead**
- 老 dev 环境保留，给 PM/QA 兜底
- 新功能必须走 feature env
- `CONTRIBUTING.md` 加规则：不直接 push master、feature 分支必须符合命名规范

---

## 5. 工作量与时间估算

| 阶段 | 工作量 | 负责 | 预计 |
|------|-------|------|------|
| P0 前置 (PAT + runner Deployment + Secrets) | 1 人日 | OPS | D+1 |
| P1 代码仓 chart + migration | 3 人日 | DEV | D+5 |
| P1bis GitOps 仓库 helmfile | 1.5 人日 | DEV+OPS | D+5 (并行) |
| P1ter 中间件改造 | 1 人日 | DBA | D+5 (并行) |
| P2 端到端联调 | 1.5 人日 | DEV+OPS | D+8 |
| P3 监控 + 切换 | 1 人日 | OPS+DEV lead | D+10 |
| **合计** | **~9 人日** | | **~2 周** |

## 6. 关键风险与缓解

| 风险 | 影响 | 缓解 |
|------|------|------|
| Self-hosted runner 全挂 | 所有 feature env 部署/销毁停滞 | 2 副本 + 监控告警 + EPHEMERAL 模式快速重建 |
| Runner pod 权限过大被滥用 | 误删生产 ns | 限制 runner 只服务 kubedl repo + Kyverno 限 ns 前缀 |
| helmfile apply 并发竞争 | 两 push 间隔太近覆盖错乱 | `concurrency.cancel-in-progress` + helmfile 单 release 内串行 |
| destroy workflow GitHub event 丢失 | 孤儿环境堆积 | cleanup workflow 每日兜底对账 (设计文档 §5.3) |
| 共享 MySQL 撑不住 N 个 env 并发 | 测试卡慢 | P2.5 阶段压测 5 env 并发，超阈值升级策略 A |
| Helm chart 多组件改造引入 dev regression | dev 环境挂 | 在 feature env 验证后再 cut 合入 dev/pre/prod 的 PR |
| 分支命名校验误伤 | 开发者 push 不上 | CI fail 信息明确写规则示例（已做） |
| 7 天 cleanup 误删活跃分支 | 丢环境数据 | dry_run 跑一周观察 + 文档强调"评审中 PR 必须保持 open" |

## 7. 决策记录 (DR)

| 编号 | 决策 | 选择 | 理由 |
|------|------|------|------|
| DR-1 | 分支前缀 | `feature/` | DNS-1123 兼容、避开 `feat-` namespace 前缀重名 |
| DR-2 | Namespace 前缀 | `feat-` | 留余量给 helm release 后缀 |
| DR-3 | 部署执行方式 | **Self-hosted runner + helmfile** | ArgoCD 内网 + feature env 短生命周期 → ArgoCD 收益小，省一个组件 |
| DR-4 | 部署仓库 | 独立 `kubedl-deploy` | GitOps 范式职责分离 |
| DR-5 | 镜像 tag | commit short SHA (7 位) | 简短、可追溯、唯一性足够 |
| DR-6 | 清理策略 | 7 天 commit + 无 open PR 时删分支 + GitHub delete event 触发 destroy | 用户已确认 |
| DR-7 | Runner 形态 | K8s Deployment, 2 replicas, EPHEMERAL | 一次性 pod 隔离 job 状态，2 副本 HA |
| DR-8 | 中间件隔离策略 | **待定 (设计文档 §6.2)** | 用户未决策 |
| DR-9 | 销毁时数据处理 | **待定** | 用户未决策 |

## 8. 下一步立即可做的事

按推荐顺序：

1. **OPS** 可以立即做 P0.1 (PAT 生成) + P0.2 (部署 runner Deployment)，不依赖任何决策
2. **DEV** 可以立即做 P1.3 (migration idempotent 化)，不依赖中间件策略决策
3. **DBA + 用户** 尽快敲定 DR-8 / DR-9，否则 P1.2 / P1bis.2 / P1ter 全部卡住
4. **OPS** 同步建 `kubedl-deploy` 仓库（P1bis.1），DEV 才能写 helmfile

完成 P0 + P1.1 (已 ✅) 后就能跑通最简链路（不含中间件、不含 ingress），先打通骨架再补血肉是建议路径。
