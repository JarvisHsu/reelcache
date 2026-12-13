---
name: Bug report
about: 报告一个可复现的问题
title: '[bug] '
labels: bug
---

## 现象

<!-- 一句话说清楚哪里不对 -->

## 复现步骤

1.
2.
3.

## 期望行为

## 环境

- Reelcache 版本 / commit:
- Windows 版本:
- Node 版本 (`node --version`):
- AList 版本:
- 网盘类型（夸克 / 115 / 阿里云盘 / …）:

## 诊断信息

```powershell
# 配置（已去掉密码）
(Get-Content cache-config.json -Raw) -replace '"(Password)"\s*:\s*"[^"]*"', '"$1":"***"'

# 最近日志
Get-Content <stateDir>\cache.log -Tail 50
```

> ⚠️ 不要粘贴 `alist.credentials.json` 的内容。

## 已尝试

<!-- 看过多 docs/troubleshooting.md？试过哪些？ -->
