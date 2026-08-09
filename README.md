# data_bak

本机 `/data` 每日自动备份到 OpenList(UC 网盘)，失败/成功时向 Telegram 推送通知。
归档超过分片阈值时自动切片上传，绕过 Cloudflare 请求体大小限制。
设计为「一处配置、多机复用」：每台机器只改 `openlist-backup.conf` 与 `.secrets/`，脚本与 cron 通用。

## 目录布局
```
data_bak/
├── openlist-backup.sh            # 备份主脚本(压缩 -> 分片 -> WebDAV -> TG 通知 -> 旧备份清理)
├── openlist-backup.conf          # 实际配置(每机不同)                                  ★gitignore
├── openlist-backup.conf.example  # 配置模板                                            ★可入 git
├── cron.d/openlist-backup        # 定时任务定义(部署到 /etc/cron.d/)                   ★可入 git
├── .secrets/                     # 凭据(密码/Bot Token/Chat ID)                        ★gitignore
│   ├── openlist-pass.txt
│   ├── tg-bot-token.txt
│   └── tg-chat-id.txt
├── staging/                      # 本地暂存归档                                        ★gitignore
├── logs/                         # 运行日志                                            ★gitignore
├── .gitignore
└── README.md
```

## 备份流程
1. `tar -czf` 将 `SOURCE_DIR`(默认 `/data`) 压缩到 `STAGING_DIR`(默认 `/data_bak/staging`)
   - staging 务必在 `SOURCE_DIR` **之外**，否则会把自己也打进包(无限递归)
2. 若归档大于 `SPLIT_SIZE`(默认 90MB)，自动 `split` 切片，分片逐个上传
3. 上传到 `${WEBDAV_URL}/${REMOTE_FOLDER}/`（WebDAV PUT，失败重试 `MAX_RETRY` 次）
4. 清理超期本地归档(`KEEP_LOCAL_DAYS`)与远端旧备份(`KEEP_REMOTE_DAYS`)
5. 通过 Telegram Bot 推送结果（成功按 `TG_NOTIFY_ON_SUCCESS` 开关，失败必推）

## 分片与恢复
- 归档 <= `SPLIT_SIZE` 时整包上传: `<name>.tar.gz`
- 归档 > `SPLIT_SIZE` 时分片: `<name>.tar.gz.000` `.001` `.002` ...
- 恢复方法:
  ```bash
  # 分片归档: 合并后解压
  cat <name>_*.tar.gz.* > restored.tar.gz
  tar xzf restored.tar.gz

  # 单片归档: 直接解压
  tar xzf <name>.tar.gz
  ```

## 远端路径说明
- vpsbak 用户的根路径在 OpenList 内部已限定为 `/uc/bak/vps`
- 故脚本上传地址为 `https://openlist.miuctl.de/dav/<REMOTE_FOLDER>/<归档或分片>`
- 真实落在 UC 网盘的 `/uc/bak/vps/<REMOTE_FOLDER>/` 下
- `REMOTE_FOLDER` 按机器命名，如 `hostdzire-in-<your-public-ip>`，便于多机并存

## 定时
服务器时区为 UTC，任务排程 `0 20 * * *`（= 次日 04:00 Asia/Taipei）。
部署/改时间后：
```bash
cp /data_bak/cron.d/openlist-backup /etc/cron.d/openlist-backup
systemctl reload cron    # cron 每分钟自动读 /etc/cron.d，reload 可即时生效
```
若要「服务器 UTC 04:00」执行，把 `0 20` 改成 `0 4`。

## 部署一台新机器（5 步）
```bash
# 1) 拉代码
git clone https://github.com/GeQainZz/data_bak.git /data_bak && cd /data_bak

# 2) 生成配置
cp openlist-backup.conf.example openlist-backup.conf
#   重点改: REMOTE_FOLDER=<标签>-<本机IP>   BACKUP_NAME=<标签>
#   可改: SOURCE_DIR / 保留天数 / BACKUP_TZ / SPLIT_SIZE / TG_NOTIFY_ON_SUCCESS

# 3) 写凭据(裸值, 每文件单行, 600)
mkdir -p .secrets
echo 'OpenList密码'   > .secrets/openlist-pass.txt
echo '123456:ABC...'  > .secrets/tg-bot-token.txt
echo '8044477409'     > .secrets/tg-chat-id.txt
chmod 600 .secrets/*.txt

# 4) 装 cron 并部署定时
apt-get install -y cron && systemctl enable --now cron
cp /data_bak/cron.d/openlist-backup /etc/cron.d/openlist-backup

# 5) 试跑一次
/data_bak/openlist-backup.sh
tail -f /data_bak/logs/openlist-backup.log
```

## 配置项说明（openlist-backup.conf）

| 分类 | 变量 | 说明 |
|---|---|---|
| 备份目标 | `SOURCE_DIR` | 要备份的本地目录 |
| | `STAGING_DIR` | 压缩暂存目录(须在 SOURCE_DIR 外) |
| 远端 | `WEBDAV_URL` | OpenList WebDAV 根 |
| | `REMOTE_FOLDER` | 本机在网盘的子目录名(多机各异) |
| | `BACKUP_NAME` | 归档文件名前缀 |
| 分片 | `SPLIT_SIZE` | 单片大小(字节); 0=不分片; 默认90MB |
| 保留 | `KEEP_LOCAL_DAYS` | 本地暂存保留天数(留空=不清理) |
| | `KEEP_REMOTE_DAYS` | 远端旧备份保留天数(留空=不清理) |
| | `MAX_RETRY` | 上传失败重试次数 |
| | `BACKUP_TZ` | 文件名/时间戳时区 |
| OpenList | `OPENLIST_USER` | WebDAV 账号 |
| | `OPENLIST_PASS_FILE` | 密码裸值文件(.secrets/) |
| | `OPENLIST_PASS` | 明文密码(与上二选一) |
| Telegram | `TG_BOT_TOKEN_FILE` | Bot Token 文件(.secrets/) |
| | `TG_CHAT_ID_FILE` | 目标 chat id 文件(.secrets/) |
| | `TG_BOT_TOKEN` / `TG_CHAT_ID` | 明文(与上二选一) |
| | `TG_NOTIFY_ON_SUCCESS` | true=成功也推, false=仅失败推 |

密码/Token/Chat ID 全部存于 `.secrets/`(已 gitignore)，conf 只放路径引用，可放心对比。

## 运维速查
```bash
/data_bak/openlist-backup.sh                 # 手动跑一次
tail -f /data_bak/logs/openlist-backup.log   # 看日志
journalctl -t openlist-backup -f             # syslog
git -C /data_bak pull                        # 更新脚本
git -C /data_bak status                      # 仓库状态
```

## 提交到 git
```bash
cd /data_bak
git remote add origin https://github.com/GeQainZz/data_bak.git
git push -u origin main
```
`.gitignore` 已排除 conf / .secrets / staging / logs，不会泄露凭据。
