---
name: ops-safety
description: 执行或建议系统级命令时触发：sysctl、iptables/ufw/firewalld、systemctl、SSH、Docker、Nginx、数据库 DDL 与批量更新、磁盘清理、日志处理。要求先只读诊断、说明影响与回滚、一次改一处、改后验证。
---

# 运维安全

项目自身规范和运维手册优先于本技能。动手前先确认：在哪台机器、是不是生产、系统和软件版本。

## 1. 执行前必须说明

任何会改变系统状态的命令，先给出下面几项，**高风险的等用户确认后再执行**：

```
命令：sudo sysctl -w net.core.somaxconn=4096
影响范围：新建监听的队列上限，已在运行的服务重启后才生效
风险：高 / 中 / 低
需要重启的服务：nginx
原值：1024（用 sysctl -n net.core.somaxconn 查到，先记下来）
回滚：sudo sysctl -w net.core.somaxconn=1024，再重启 nginx
验证：ss -lnt 看 Send-Q；curl -I http://127.0.0.1
```

| 风险 | 标准 | 例子 |
|---|---|---|
| 高 | 可能中断服务、丢数据、失去连接 | 防火墙、SSH、内核参数、DDL、删卷、无备份的批量更新 |
| 中 | 影响部分功能，能较快恢复 | 应用配置、环境变量、重启单个服务 |
| 低 | 影响很小，随时可撤 | 日志级别、只读查询 |

**回滚方案要完整**，五步缺一不可：恢复配置 → 重新加载 → 重启受影响的服务 → 恢复依赖它的应用 → 验证。改之前就把原值和原文件备份好，不能等出问题了再找。

容易写错的回滚：删掉 `/etc/sysctl.d/99-x.conf` 再执行 `sysctl --system`，**不会**把参数恢复成原值，它只会重新应用剩下的文件。必须用改之前记录的值 `sysctl -w` 写回去，或者重启机器。

## 2. 排查原则

1. **先只读诊断**：看状态、日志、配置、端口、最近改过什么。没有证据之前不改配置。
2. **一次只改一个变量**，验证后再做下一步。同时改几处，好了不知道是哪个起作用，坏了不知道撤哪个。
3. **不扩散问题**：改 A 出了问题，先把 A 完全恢复，不要接着改 B、C。
4. **不动用户说正常的配置**，也不顺手优化其他配置。
5. 无效的改动立刻撤回，不留在系统里。

只读诊断的起点：

```bash
systemctl status nginx --no-pager
journalctl -u nginx --since '30 min ago' --no-pager | tail -n 100
ss -lntp
docker ps -a
docker logs --since 30m --tail 200 <容器>
```

## 3. 防火墙与 SSH：别把自己锁在外面

- 先放行当前 SSH 端口，再启用防火墙或修改默认策略。默认策略是 `DROP` 时执行 `iptables -F`，会立刻断开并且连不回来。
- **远程修改先挂一个定时回滚**，确认能新建连接后再取消：

```bash
sudo sh -c 'iptables-save > /root/iptables.before'
sudo systemd-run --unit=fw-rollback --on-active=5min /bin/sh -c 'iptables-restore < /root/iptables.before'

# 改完规则，另开一个终端确认能登录，再取消回滚
sudo systemctl stop fw-rollback.timer
```

用 ufw 时，回滚命令换成 `ufw --force disable`；firewalld 先不加 `--permanent`，用 `--timeout=5m` 让规则自动失效，确认后再持久化。

- 改 SSH：`sshd -t` 检查语法 → reload → **保留当前会话**，另开终端验证 → 才关旧端口、旧登录方式。
- Ubuntu 22.10+ 默认由 `ssh.socket` 监听。改端口后只重启 `ssh` 不生效，需要 `systemctl daemon-reload` 再 `systemctl restart ssh.socket`。
- 云服务器还有安全组，是另一层；改端口两边都要放行。确认有控制台（VNC）可用再动手。
- 本机临时规则重启就没了，要确认持久化方式（`netfilter-persistent`、ufw、firewalld），不要几种混用。

## 4. Docker

**破坏性命令**

| 命令 | 后果 |
|---|---|
| `docker compose down -v` | 删除 compose 里声明的命名卷，**数据库数据一起没了** |
| `docker system prune -a --volumes` | 删除所有未使用的镜像、停止的容器、网络和匿名卷；Docker 23 之前连命名卷也删 |
| `docker volume prune -a` | 删除所有没有容器在用的命名卷；容器只要停止并删除过，它的卷就算「未使用」 |
| `docker rm -f` 数据库容器 | 没挂卷的话数据直接丢失，先用 `docker inspect` 看 `Mounts` |

清理前先看 `docker system df -v` 和 `docker volume ls`，按类型逐项清：`docker builder prune`、`docker image prune`，都加上 `--filter until=168h` 之类的条件。

**端口会绕过 ufw**。`-p 5432:5432` 由 Docker 直接写 NAT 规则，流量不经过 ufw 的 INPUT 链，`ufw deny 5432` 无效，数据库会暴露在公网。

- 只给本机或反向代理用的，写 `127.0.0.1:5432:5432`；只给其他容器用的，不要发布端口。
- 确实要按来源限制，规则加在 `DOCKER-USER` 链。包到这里时已经做过 DNAT，匹配原始端口要用 `-m conntrack --ctorigdstport`。
- 从**另一台机器**验证端口是否可达，在本机测没有意义。

**重启与生效**

- 改了 compose 文件或环境变量：`docker compose restart` 不生效，要用 `docker compose up -d` 重建容器。
- `systemctl restart docker` 会停掉所有容器（没开 `live-restore` 时），没设重启策略的不会自己回来。只改了 `registry-mirrors`、`insecure-registries`、`debug`、`live-restore` 这类支持热加载的选项时，用 `systemctl reload docker`。
- 清空 iptables 或重启 firewalld 会丢掉 Docker 的规则，容器网络会断，需要重启 Docker。
- `sysctl --system` 可能把 `net.ipv4.ip_forward` 改回 0，容器随之断网；改内核网络参数后要检查这一项。
- 单文件 bind mount（如挂载 `nginx.conf`），编辑器用「写新文件再替换」的方式保存后，容器里看到的还是旧文件，要重建容器，或者改为挂载目录。

## 5. 服务重载与 CDN

- 先检查语法再重载：`nginx -t && nginx -s reload`。能 reload 就不 restart。
- 改了 unit 文件要先 `systemctl daemon-reload`；`enable` 只管开机启动，不会立刻启动。
- 站点在 Cloudflare 等 CDN 后面时，下面几项不要随意改：DNS 记录和代理状态（会暴露源站 IP 或切断流量）；SSL 模式（`Flexible` 加源站强制 HTTPS 会无限重定向）；源站的内核网络参数和防火墙（可能只误伤 CDN 回源）。源站防火墙按来源限制时，要放行 CDN 的全部 IP 段。

## 6. 磁盘占满

```bash
# 空间和 inode 都要看，inode 用完也会报 No space left on device
df -h
df -i
sudo du -xhd1 /var | sort -h | tail
# 已删除但仍被进程占用的文件，du 看不到
sudo lsof +L1
sudo docker system df
```

- 正在写入的日志不要 `rm`，进程还占着文件，空间不会释放。用 `truncate -s 0 <文件>`；已经删了就重启那个进程。
- 容器日志默认无限增长，在 `/etc/docker/daemon.json` 设 `max-size` 和 `max-file`，只对新建的容器生效。
- systemd 日志用 `journalctl --vacuum-size=500M`。
- **绝不手动删 `pg_wal`、`ibdata1`、binlog 文件**。PostgreSQL 的 WAL 堆积，先查失效的复制槽（`pg_replication_slots`）和归档失败；MySQL 用 `PURGE BINARY LOGS`，先确认从库已经读完。
- 清理后找出增长原因，否则很快又满。

## 7. 数据库

表结构修改、批量更新和删除、数据迁移，执行前先备份。

- **没恢复过的备份不算备份**。恢复到一个临时库，核对关键表行数。`pg_dump` 不含角色和全局对象，需要另外 `pg_dumpall --globals-only`。
- 批量 `UPDATE` / `DELETE`：先用同样的条件 `SELECT count(*)`，在事务里执行，核对影响行数后再提交。大批量按主键分批，每批几千行（经验值），避免长事务和主从延迟。
- 确认连的是哪个库：`SELECT current_database(), inet_server_addr();`，MySQL 用 `SELECT DATABASE(), @@hostname;`。

**DDL 会锁表**，表大或访问频繁时先读 `references/online-ddl.md`，内容包括 PostgreSQL 的 `lock_timeout`、`CONCURRENTLY`、约束分步添加，MySQL 的 `ALGORITHM` / `LOCK`，以及被锁住时怎么查。最低要求：

- PostgreSQL：执行前设 `SET lock_timeout = '3s'`，加索引用 `CREATE INDEX CONCURRENTLY`。
- MySQL：语句里显式写 `ALGORITHM=INSTANT` 或 `INPLACE, LOCK=NONE`，做不到会直接报错，不会悄悄锁表。

## 8. 密钥与日志

- 不把密码写在命令行参数里，`ps` 和 shell 历史都能看到。用环境变量文件、`~/.pgpass`、`--password-stdin`、交互输入。
- `docker inspect`、`docker compose config`、`env`、`systemctl show` 的输出含明文密钥，贴出来之前先遮盖。
- 发现密钥已经进了日志、镜像层或 git 历史，处理办法是**更换密钥**，删记录不够。
- 配置文件里有密钥时，权限设为 600，备份文件也一样。

## 9. 完成后

用用户的访问方式验证，不能只看命令没报错：

- 服务是运行状态，日志没有新错误，端口从外部可达，关键页面或接口正常。
- 需要长期生效的，确认重启后仍有效（已写入配置、已 `enable`）。
- 撤掉临时规则、临时端口、调试开关、定时回滚任务。
- 告诉用户：改了什么、原值是什么、怎么回滚、哪些没有验证。
