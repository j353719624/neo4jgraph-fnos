# Neo4j 图数据库 (GraphRAG) for fnOS（飞牛）

Neo4j 2025.10.1 原生 fnOS 应用（FPK），自包含 Temurin JRE 21 与全部二进制，安装零联网下载。内置 **APOC Core** 与 **GenAI 插件**，为 [WeKnora](https://github.com/Tencent/WeKnora) 的 GraphRAG（实体/关系图谱检索）提供图数据库底座，也可独立使用。

## 特性

- **Neo4j 2025.10.1 Community**：theseus 风格自包含分发（bin/lib/jre 全随包），不依赖系统 Java 或 apt
- **APOC Core 2025.10.1 内置启用**：WeKnora GraphRAG 依赖的 `apoc.merge.node`、`apoc.merge.relationship`、`apoc.periodic.iterate` 等动态标签/批量过程开箱即用
- **GenAI 插件内置**：`genai.vector.*` 过程可用于向量索引管理
- **仅 bolt 监听 127.0.0.1**：HTTP 端口关闭（减少攻击面），数据卷持久化，卸载默认保留
- **应用中心全生命周期管理**：向导填端口/密码，应用设置页在线调端口与内存

## 安装

应用中心 → 手动安装 → 选择 `neo4jgraph_2025.10.1.fpk`，按向导填写：

| 向导项 | 默认 | 说明 |
|---|---|---|
| bolt 端口 | 7687 | 与 WeKnora 默认对接值一致 |
| neo4j 密码 | 必填 | ≥8 位（仅字母数字，`#`/`$` 会被安装器截断） |
| JVM 堆内存 | 1024 MB | 按需调整 |
| 页缓存 | 512 MB | 按需调整 |

## WeKnora 对接

WeKnora 的 `.env` 中保持/填写：

```
NEO4J_ENABLE=true
NEO4J_URI=bolt://127.0.0.1:7687
NEO4J_USERNAME=neo4j
NEO4J_PASSWORD=<向导密码>
```

重启 WeKnora 即完成对接。

## 数据位置

- 图数据：`/vol2/@appdata/neo4jgraph/data`
- 日志：`/vol2/@appdata/neo4jgraph/logs`
- 备份共享：`neo4jgraph/backup`

## 构建

Neo4j 发行树从官方 Docker 镜像 `neo4j:2025.10.1` 中复制（bin/lib）+ 官方镜像自带 JRE（jre/）+ APOC/GenAI 插件 jar（labs/products 目录）组装为 `neo4j.tar.gz` 放入 `app/`，`fnpack build` 即得 FPK。无需联网下载任何组件。

## 版本

- 2025.10.1：Neo4j Community 2025.10.1 + APOC Core 2025.10.1 + GenAI 2025.10.1 + Temurin JRE 21.0.9
- 上游：https://neo4j.com ，遵循 GPL v3（Community Edition）与各自组件许可
