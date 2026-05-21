# Feature 环境部署试验记录

> 状态：进行中
> 作者：max.zhang
> 起始日期：2026-05-21
> 关联文档：`design/feature-env.md`（kubedl 完整方案）、`design/feature-env-implementation.md`（实施计划）

## 1. 试验目标

在把完整方案落到 kubedl 之前，先用 `atlas-cicd` 这个空仓做一次端到端"骨架"试验，回答几个问题：

1. **CI 编排是否真能跑通**：feature 分支 push → 公网 runner 构镜像 → 内网 self-hosted runner `helmfile apply` 这条链路，文档里推演过，实际跑能不能通？
2. **K8s + self-hosted runner 是否就绪**：Runner pod 的 ServiceAccount 权限、能否创建 `feat-*` namespace、helmfile 在 runner 镜像里是否可用 —— 这些 P0 级前置在 kubedl 上线前要先在试验仓里验证。
3. **delete event → destroy 闭环是否可靠**：GitHub `delete` event 是否稳定触发、helmfile destroy + `kubectl delete ns` 是否能干净回收。
4. **分支命名校验 / cleanup cron 是否按预期生效**。
5. **暴露问题**：实际跑的过程里有哪些 design 文档没覆盖到的坑（image pull secret、ingress class、DNS、自有 registry 鉴权等）。

**非目标**（这次试验先不做）：
- 中间件（MySQL/Redis/MQ）—— 单组件载体不需要
- 多组件 helm chart 拆分 —— 一个 Deployment 就够验证流程
- 独立 GitOps 仓库（`kubedl-deploy` 那一套）—— 单仓简化掉跨仓 PAT，验证完再拆
- 灰度切换、Kyverno ns 前缀限制、Prometheus 告警 —— 属于 P3 收尾，先把 P0/P2 骨架打通

## 2. 与原方案的差异

| 维度 | kubedl 完整方案 | atlas-cicd 试验版 | 原因 |
|------|---------------|-----------------|------|
| 部署对象 | kubedl-controller + backend + billing | 单个 `atlas-cicd` HTTP server | 验证 CI 编排不需要复刻业务复杂度 |
| Chart 仓库 | 独立 `kubedl-deploy` | 与代码同仓 (`charts/` + `helmfile.yaml` 在本仓) | 省一个仓 + PAT，等流程跑通再拆 |
| Deploy job checkout | `actions/checkout@v4` + `repository: kubedl-deploy` + `DEPLOY_REPO_TOKEN` | `actions/checkout@v4` 默认 (同 commit) | 见上 |
| Destroy job checkout | 同上，固定 main | `actions/checkout@v4 ref: main` 拿本仓 main 分支 | 分支已被删除，必须用 main 上的 helmfile 兜底 |
| 镜像数 | 3 个 (3 次 docker/build-push-action) | 1 个 | 单组件 |
| Migration Job | helm pre-install Hook | 无 | 单组件无 DB |
| 共享中间件清理 | destroy workflow 末尾跑 `DROP DATABASE` + Redis SCAN+DEL | 无 | 不接中间件 |
| Wait for rollout | 循环 3 个 deployment | `kubectl rollout status deployment` (整个 ns) | 单组件 |
| 镜像 tag | commit short SHA (7 位) | 同 | 保持一致 |
| 分支命名校验正则 | `^[a-z][a-z0-9-]{1,38}[a-z0-9]$` | 同 | 保持一致 |
| Cleanup cron | UTC 02:00 每日，7 天 stale + 无 open PR | 同 | 保持一致 |

## 3. 仓库结构（试验版）

```
atlas-cicd/
├── main.go                          # 最小 Go HTTP server (/healthz, /version)
├── go.mod
├── Dockerfile                       # 多阶段构建, distroless runtime
├── helmfile.yaml                    # 接 state values: namespace, imageTag, featureName
├── environments/
│   └── feature.yaml.gotmpl          # feature env 通用 values
├── charts/
│   └── atlas-cicd/                  # 单 Deployment + Service + Ingress
│       ├── Chart.yaml
│       ├── values.yaml
│       └── templates/
│           ├── _helpers.tpl
│           ├── deployment.yaml
│           ├── service.yaml
│           └── ingress.yaml
├── .github/workflows/
│   ├── ci.yaml                      # PR/main: go fmt+vet+build, helm lint+template
│   ├── docker-image-ci.yml          # feature/**: build (公网) + deploy (self-hosted)
│   ├── feature-env-destroy.yml      # delete event → helmfile destroy + ns 删
│   └── feature-env-cleanup.yml      # 每日 cron 删 stale 分支
└── design/
    ├── feature-env.md               # (原方案, 保留)
    ├── feature-env-implementation.md
    └── feature-env-experiment.md    # 本文档
```

## 4. 试验前的前置确认

跑试验之前 OPS 帮我确认：

| 项 | 状态 | 备注 |
|---|------|------|
| K8s 集群可用 | ☐ 待确认 | 哪个集群？dev / 专用 sandbox? |
| Self-hosted runner 已注册到 `MaxZhang-77/atlas-cicd` repo | ☐ 待确认 | labels: `self-hosted, internal-net` |
| Runner pod 有创建 `feat-*` namespace 权限 | ☐ 待确认 | 见 `feature-env-implementation.md` P0.2 ClusterRole |
| Runner 镜像内置 `helmfile` / `helm` / `kubectl` | ☐ 待确认 | design 文档明确指出 `myoung34/github-runner` 默认不含 helmfile |
| 镜像仓库：GHCR | ✅ 选定 | 镜像名 `ghcr.io/maxzhang-77/atlas-cicd`，workflow 用 `secrets.GITHUB_TOKEN` push，无需额外 secret |
| GHCR package 可见性 | ☐ 待确认 | 首次 push 后到 `https://github.com/users/MaxZhang-77/packages/container/atlas-cicd/settings` 把可见性改 **Public**（试验阶段免 pull secret） |
| Ingress controller 已部署，`feat.example.com` 通配域名指向 ingress LB | ☐ 待确认 | 不通的话先用 port-forward 验证 |
| 镜像 pull secret 已配置到默认 ServiceAccount（或 chart 里加 imagePullSecret） | ☐ 待确认 | 否则 pod 起不来 |

> 这一节是真要跑前的 checklist。若有任一项未就绪，先回到 `feature-env-implementation.md` P0 阶段。

## 5. 验证步骤

按顺序跑，每步留出执行结果填位。

### 5.1 静态校验（无 K8s 依赖，本地即可）

```bash
# Go 编译
go build ./...

# Helm chart 渲染
helm lint ./charts/atlas-cicd --set ingress.host=feat-test.feat.example.com
helm template atlas-cicd ./charts/atlas-cicd \
  --namespace feat-test \
  --set image.tag=abc1234 \
  --set featureName=test \
  --set ingress.host=feat-test.feat.example.com
```

**结果**：本地执行通过 ✅（chart 渲染出 1 Service + 1 Deployment + 1 Ingress；helm lint 仅 INFO 提示 icon 未配置）

### 5.2 第一条 feature 分支端到端

```bash
git checkout -b feature/test-pipeline
git push -u origin feature/test-pipeline
```

**预期**：
1. `docker-image-ci.yml` build job ~3-5 min，推出 `${DOCKER_REGISTRY}/atlas-cicd:<sha>` 镜像
2. deploy job 在 self-hosted runner 跑 `helmfile -e feature apply`，创建 namespace `feat-test-pipeline`，pod Ready
3. `kubectl -n feat-test-pipeline get ingress` 拿到 `https://feat-test-pipeline.feat.example.com`
4. `curl https://.../healthz` → `ok`，`curl https://.../version` → `{"version":"<sha>",...}`

**实际结果**：

- [ ] build job 跑通时间：______
- [ ] deploy job 跑通时间：______
- [ ] namespace 创建：______
- [ ] pod Ready：______
- [ ] ingress host 可访问：______
- [ ] `/version` 返回 imageTag 正确：______

**遇到的问题与解决**（占位）：
- 

### 5.3 迭代 push 滚动更新

```bash
git commit --allow-empty -m "trigger iteration"
git push
```

**预期**：5-6 min 内 pod 滚动到新 image tag；`concurrency.cancel-in-progress: true` 保证连续 push 只跑最新一次。

**实际结果**：
- [ ] 滚动延迟（push → 新 pod Ready）：______
- [ ] `/version` 返回新 SHA：______

### 5.4 分支命名校验（负用例）

```bash
git checkout -b feature/BadName  # 大写
git push -u origin feature/BadName
```

**预期**：build job 在 `Validate feature branch name` 步骤 fail，打印规则说明。

**实际结果**：______

### 5.5 分支删除级联回收

```bash
git push origin --delete feature/test-pipeline
```

**预期**：
- GitHub 触发 `delete` event → `feature-env-destroy.yml` 启动
- self-hosted runner 跑 `helmfile destroy` → `kubectl delete ns feat-test-pipeline`
- 1-2 min 后 `kubectl get ns feat-test-pipeline` 返回 NotFound

**实际结果**：
- [ ] destroy workflow 触发时延：______
- [ ] namespace 完全消失时延：______
- [ ] helm release 已清理：______

### 5.6 双分支并发互不影响

```bash
git checkout -b feature/conc-a && git push -u origin feature/conc-a
git checkout -b feature/conc-b && git push -u origin feature/conc-b
```

**预期**：两个 deploy job 并发跑（self-hosted runner 至少 2 副本支撑），两环境互不影响。

**实际结果**：
- [ ] 是否同时跑：______
- [ ] 各自 ingress URL：______

### 5.7 Cleanup workflow dry_run

```bash
gh workflow run feature-env-cleanup.yml -f dry_run=true
gh run watch
```

**预期**：log 列出 7 天 + 无 open PR 的分支但不删。

**实际结果**：______

### 5.8 Runner 故障演练（可选）

```bash
kubectl -n github-runners scale deployment kubedl-runner --replicas=0
git commit --allow-empty -m "should hang" && git push
# 看 deploy job 卡 Waiting for a runner
kubectl -n github-runners scale deployment kubedl-runner --replicas=2
# 看 deploy job 自动续上
```

**实际结果**：______

## 6. 试验中发现的问题与决策

> 边跑边记。每个条目格式：`日期 | 现象 | 原因 | 处理`。

| 日期 | 现象 | 根因 | 处理 / 后续 action |
|------|------|------|-------------------|
| | | | |

## 7. 试验结论（待填）

跑完 §5 之后填这一节：

### 7.1 验证通过的项
- 

### 7.2 暴露但暂未修的问题
- 

### 7.3 给 kubedl 落地的建议（基于试验反馈）
- 

### 7.4 是否阻塞 kubedl 上线
- ☐ 是 / ☐ 否，理由：

## 8. 试验完成后的清理

试验跑通后：
1. 留下本文档作为 kubedl 落地前的参考
2. 删除 `feature/test-*` 系列试验分支（destroy workflow 自动回收 namespace）
3. 不删 `charts/` / `helmfile.yaml` / Go 服务 —— 留着方便后续回归验证；如果 atlas-cicd 仓有其他用途，再决定是否整理

## 9. 与 design 文档的对账

试验跑完后回看 `design/feature-env.md`，确认 §3 / §4 / §5 描述是否要根据实际经验修订。已识别的潜在修订点：

- §3.4 流程图：deploy job checkout 哪个仓的措辞可以更明确（同 commit vs main vs 独立仓）
- §5.2 destroy 流程图里的 "Cleanup 共享中间件" 节点在无中间件场景下是 no-op，文档应明确
- §7.1 secrets 表里 `DEPLOY_REPO_TOKEN` 在单仓模式下不需要

---

> **当前进度**：仓库改造已完成（§3 全部到位、§5.1 静态校验通过），等 §4 前置就绪后即可开始 §5.2 起的真实跑。
