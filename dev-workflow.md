# 开发流程指南

> 面向 kubedl 开发者。本文档配套技术方案 `docs/design/feature-env.md`，重点讲**怎么做**，不讲为什么。
> 最后更新：2026-05-20

## 0. 前置准备 (一次性)

每个新人入职后做一次：

| 项 | 怎么拿 | 验证 |
|---|--------|------|
| GitHub 仓库写权限 | 找 max.zhang 加到 `AtlasCloudTeam/kubedl` repo | `git push` 能推 |
| K8s kubeconfig (只读) | 找 DevOps 发 | `kubectl get ns | grep feat-` 能列出现有 feature env |
| 镜像仓库读权限 | 一般已通过 K8s pull secret 配好，本机不需要 | `kubectl get pods -n feat-xxx` 不卡 ImagePullBackOff |
| 共享 MySQL / Redis 凭据 (调试用) | 找 DevOps 拿 | `mysql -h <host> -u ...` 能连 |

**⚠️ 注意**：feature 环境用的中间件是**共享实例**（见技术方案 §6），不要：
- 在共享 DB 跑 `DROP DATABASE` / `TRUNCATE` 跨库语句
- 在共享 Redis 跑 `FLUSHALL` / `FLUSHDB`
- 在共享 MQ 删别人的 topic
- 误删别人的 feature env 数据（你只能动 `kubedl_feat_<你的分支>` 这个库）

## 1. 起一条 feature 分支

```bash
git checkout master
git pull origin master
git checkout -b feature/<name>     # 比如 feature/oss-transfer
git push -u origin feature/<name>  # 首次 push 触发 CI
```

**`<name>` 命名规则（CI 强校验，不合规会 fail）**：
- `^[a-z][a-z0-9-]{1,38}[a-z0-9]$`
- 小写字母开头，仅 `[a-z0-9-]`，长度 3-40，不以 `-` 结尾
- ✅ 合规：`feature/oss-transfer`、`feature/api-key-list`、`feature/fix-redis-leak`
- ❌ 违规：`feat/foo`（错前缀）、`feature/Foo`（大写）、`feature/foo_bar`（下划线）、`feature/123`（数字开头）、`feature/foo-`（尾部短横）

**注意事项**：
- 分支名最终会变成 namespace `feat-<name>`，**起名时想清楚 QA 可读性**，别叫 `feature/x` 这种没语义的
- 不要在 master 上直接 commit，也不要从 release 分支拉 feature
- 别多人共用一条 feature 分支，**一人一条**（环境共享会出现互相覆盖镜像）

## 2. 等首次环境创建 (约 3 分钟)

首次 push 后，按以下顺序观察：

```bash
# Step 2.1: 看 CI 跑完没 (build + deploy 两个 job)
gh run watch
# 或浏览器开 https://github.com/AtlasCloudTeam/kubedl/actions

# Step 2.2: build job ~5min, deploy job ~30s. deploy job 末尾会打印 ingress URL.
#  - build job 跑在公网 runner (GitHub-hosted)
#  - deploy job 跑在内网 self-hosted runner, 直接调 helmfile apply

# Step 2.3: 看 namespace 起来了没
kubectl get pods -n feat-<name>
kubectl get ingress -n feat-<name>
```

**架构提示**：deploy job 跑在内网 self-hosted runner pod 里，由它直接 `helmfile apply` 操作 K8s。CI 日志里能看到完整 helmfile diff / apply / rollout 输出，**绝大多数部署问题在 CI 日志里就能定位**，不需要登 K8s。

**首次必看的几个东西**：
- deploy job 卡 `Waiting for a runner`：self-hosted runner 全挂或忙，看 `kubectl -n github-runners get pods`
- Migration Job 失败 (CI 日志可见)：DB 凭据错 / migration 不幂等，看 Job log
- pod 持续 `CrashLoopBackOff`：看 `kubectl logs -n feat-<name> <pod>`
- `ImagePullBackOff` 持续：build job 推镜像可能失败了，回去看 build job 日志

**注意事项**：
- 别在 1 分钟内反复 push，`concurrency.cancel-in-progress` 会取消上一次 deploy，浪费时间
- 等不及看部署进度，可以 follow deploy job 日志：`gh run watch` 或 `kubectl -n feat-<name> get events -w`

## 3. 访问 feature 环境

### 3.1 通过 Ingress (推荐)

每个 feature env 自动配 ingress，URL 模式（具体由 GitOps 仓库的 chart 决定）：
```
https://feat-<name>.<dev-domain>/
```

### 3.2 通过 port-forward (内部接口调试)

```bash
kubectl port-forward -n feat-<name> svc/backend 9099:9099
# 然后本机访问 http://localhost:9099
```

### 3.3 连共享中间件 (用本分支的 DB)

```bash
# MySQL: 注意 DB 名带分支后缀
mysql -h <shared-mysql-host> -u <user> -p kubedl_feat_<name>

# Redis: 你的所有 key 都带前缀 feat-<name>:
redis-cli -h <shared-redis-host>
> KEYS feat-<name>:*

# MQ: topic 也加了前缀
# 比如 Kafka topic: feat-<name>.job-events
```

**注意事项**：
- 千万**不要直接连 dev 环境的 DB**（`kubedl` 这个 default DB），那是 dev 环境用的
- 看到别人的 key/topic 不要乱删，前缀机制只是逻辑隔离不是物理隔离
- 调试完记得清理你写入共享 Redis 的临时 key

## 4. 迭代开发

```bash
# 改代码, 提交, 推送
git add -p
git commit -m "..."
git push
```

每次 push 自动：
1. build job 构镜像并推 (~3-5 分钟, 公网 runner)
2. deploy job 跑 helmfile apply (~30 秒, 内网 self-hosted runner)
3. helmfile diff / upgrade / rollout status 全过

**端到端延迟约 5-6 分钟**（绝大部分时间在镜像构建）。deploy job 跑完那一刻 pod 就已经滚动到新镜像了。

**怎么知道部署完成**：
- ArgoCD UI 上 Application 进入 `Synced + Healthy`
- `kubectl get pods -n feat-<name>` 看到 pod 的 image tag 是你最新 commit 的短 SHA：
  ```bash
  kubectl get pod -n feat-<name> -o jsonpath='{.items[*].spec.containers[*].image}' | tr ' ' '\n' | sort -u
  ```

**注意事项**：
- DB schema 改动需要**同时改 migration 脚本**，否则旧 schema 跑新代码 panic
- 如果改动包含新的 env var / config，需要去 GitOps 仓库 `kubedl-deploy` 改 helm values 才能生效（这个 PR 是独立的）
- 改 helm values 后 ApplicationSet 会自动 pick up，但有 3 分钟延迟。可在 ArgoCD UI 手动 refresh 加速

## 5. DB 变更注意事项

涉及表结构改动时按这个顺序：

1. 在 `tools/migration/` 加新的 migration 文件
2. 本地跑 `go run tools/migration/main.go up` 验证 (连你的 feat 库)
3. 提交 + push
4. CI 自动构镜像，**helm chart 的 pre-install Hook Job 会自动跑 migration**（前提是 chart 配置了，见 §6.3 of 技术方案）
5. 如果 Hook 没自动跑（chart 没配），需手动：
   ```bash
   kubectl run -n feat-<name> migrate --rm -it --restart=Never \
     --image=<registry>/vcv-dg/backend:<sha> \
     --command -- /backend migrate up
   ```

**注意事项**：
- 不要写**破坏性 schema 改动**（drop column / rename table），多个 feature env 共用 MySQL 实例时影响别人。必须 drop 时先和团队对齐
- migration 必须支持回滚（写 `down` 方法），否则 feature env 销毁切回 master schema 时会卡

## 6. 提 PR

```bash
gh pr create --base master --title "..." --body "..."
# 或网页提
```

PR 标题里建议带上你的 feature env 名（便于 reviewer 直接访问验证）：
```
feat(billing): batch set discount [env: feat-batch-discount]
```

PR 描述里建议带：
- 本地验证截图 / API 调用 log
- DB schema diff（如有）
- feature env URL（让 reviewer / PM 自己点）

**注意事项**：
- 有 open PR 时**清理 workflow 会豁免你的分支**，不会被 7 天 cron 误删
- PR 卡住超过 7 天，CI 不会自动重建镜像（除非你 push 新 commit）

## 7. 合并 PR

合并时**勾选 "Delete branch"**（默认就是勾上的）：

```
[x] Delete branch after merge
```

合并后自动：
1. GitHub 删 `feature/<name>` 分支
2. GitHub 触发 `delete` event → `feature-env-destroy.yml` workflow 启动
3. self-hosted runner 跑 `helmfile destroy` + `kubectl delete namespace`
4. 同 workflow 末尾跑 `DROP DATABASE kubedl_feat_<name>` 清共享 DB

**销毁时**：
- DB `kubedl_feat_<name>`：根据销毁策略（技术方案 §6.4），可能自动 drop 也可能保留 7 天
- Redis 前缀 key：脚本会异步清理
- MQ topic：脚本会异步清理

> ⚠️ **如果你的环境里手动写了重要数据要保留**（比如帮 PM 录了 demo 数据），合并前先 dump：
> ```bash
> mysqldump -h <host> kubedl_feat_<name> > backup.sql
> ```

## 8. release 分支流程

当一组 feature 通过验收，要预发布到 pre 环境：

```bash
git checkout master
git pull
git checkout -b release/x.y.z   # 比如 release/0.5.0
git push -u origin release/x.y.z
```

CI 行为：
- 构镜像，tag = commit short SHA
- **不部署 feature env**（ApplicationSet 不监听 release/）
- pre 环境部署走 DevOps 另外的流水线（不在本文档范围）

**注意事项**：
- release 分支不要做新 feature，只接 cherry-pick 的 bug fix
- release 分支的 PR base 是 master，不是其他 release

## 9. master tag 流程

预发验证通过，正式发版：

```bash
git checkout master
git pull
git tag v0.5.0
git push origin v0.5.0
```

CI 行为：
- 构镜像，tag = `v0.5.0`
- **不自动部署生产**，prod 升级走 DevOps 手动审批流程

**注意事项**：
- tag 命名严格 `vX.Y.Z`（必须以 v 开头，CI 的 `tags: ['v*']` 才匹配）
- 不要给 release 分支打 tag，只在 master 上打
- tag 推送后**不可改**，发现问题需要新 tag (`v0.5.1`) 而不是 force-push

## 10. 紧急情况处理

| 场景 | 怎么办 |
|------|--------|
| feature env 起不来想看实时日志 | `kubectl logs -n feat-<name> -l app=backend -f --tail=200` |
| 想强制重建 feature env | `git commit --allow-empty -m "rebuild" && git push`，触发完整 CI |
| 想直接复用旧镜像不 rebuild | 在 GitHub Actions 手动 re-run 上次 deploy job |
| deploy job 卡 `Waiting for a runner` | self-hosted runner 全挂，找 OPS 看 `kubectl -n github-runners get pods` |
| `helmfile apply` 报 forbidden | runner ServiceAccount 权限不够，找 OPS 补 RBAC |
| 误删了 feature 分支但 namespace 还在 | `feature-env-destroy.yml` 应当已触发，等 1-2 分钟；急的话手动 `kubectl delete ns feat-<name>` |
| 误删了 feature 分支但分支还有未合并代码 | `git reflog` 或 GitHub 的 deleted branches 页面恢复 ref，然后 `git push` 重建环境 |
| CI 一直失败但本地编译通过 | 看 CI runner 上 GO 版本（`vars.GO_VERSION`），可能和本地不一致 |
| 推完镜像但 pod 没更新 | 看 deploy job 是否跑了 (workflow_dispatch 不跑 deploy)，看 helmfile diff/apply 输出 |

## 11. Checklist：起新 feature 自查表

push 第一次前快速过一遍：

- [ ] 分支名符合 `feature/<name>` 规则（小写、`[a-z0-9-]`、3-40 字符）
- [ ] 一个人一条分支
- [ ] 本地编译通过 (`make` 或 `go build`)
- [ ] 如果改了 DB schema，写了 migration 且本地跑过
- [ ] 如果加了新 env var，在 GitOps 仓库的 helm values 同步加了
- [ ] PR 提了，标题带了 `[env: feat-<name>]` 便于他人访问

## 12. 相关文档

- 技术方案：`docs/design/feature-env.md`
- 实施计划：`docs/design/feature-env-implementation.md`
- CI workflow：`.github/workflows/docker-image-ci.yml`
- 清理 workflow：`.github/workflows/feature-env-cleanup.yml`
- 销毁 workflow：`.github/workflows/feature-env-destroy.yml`
- GitOps 部署仓库：https://github.com/AtlasCloudTeam/kubedl-deploy （待建库）
