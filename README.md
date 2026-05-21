# atlas-cicd

Feature 分支部署流水线的**试验仓**：在把完整方案落到 kubedl 之前，先在这里用一个最小 Go HTTP server 把
"push feature/* → 构镜像 → helmfile apply 到 feat-* namespace → 分支删 → 自动回收" 整条链路跑通。

## 文档

- `design/feature-env.md` — 完整技术方案（针对 kubedl）
- `design/feature-env-implementation.md` — 实施计划
- `design/feature-env-experiment.md` — **本次试验记录**（进度 + 验证步骤 + 结果占位）
- `dev-workflow.md` — 面向开发者的使用流程

test
## 仓内结构

```
main.go / Dockerfile           # 最小载体: GET /healthz, /version
helmfile.yaml                  # 接 namespace/imageTag/featureName state values
environments/feature.yaml.gotmpl
charts/atlas-cicd/             # 单 Deployment + Service + Ingress
.github/workflows/
  ci.yaml                      # PR/main: go build + helm lint/template
  docker-image-ci.yml          # feature/**: build + deploy (self-hosted runner)
  feature-env-destroy.yml      # delete event 兜底回收
  feature-env-cleanup.yml      # 每日 cron 删 stale 分支
```

## 怎么开始

按 `design/feature-env-experiment.md` §4 的前置 checklist 跑一遍，然后从 §5.2 开始按步骤验证。
