# 低配版 (0.1 vCPU / 512MB RAM / 2GB SSD)
# nginx:alpine 压缩体积约 27MB，nginx:latest(Debian) 约 64MB；
# dashboard/agent/cloudflared 都是 Go 静态二进制，musl 下可直接运行。
FROM nginx:alpine

# 只装脚本实际用到的工具：
#   bash    start/backup/restore/renew/restart 脚本
#   curl    下载二进制 + GitHub API（替代 wget，少一个包）
#   unzip   解压 dashboard/agent（需 -P 密码支持，busybox 版没有）
#   zip     备份打包加密
#   sqlite  sqlite3 CLI 在线备份
#   jq      GitHub API JSON 解析
#   openssl 自签名证书
#   python3 备份 payload 流式生成
#   procps  pgrep/pkill/ps（busybox 版参数不全）
#   tzdata  Asia/Shanghai 时区
RUN apk add --no-cache \
        bash \
        curl \
        unzip \
        zip \
        sqlite \
        jq \
        openssl \
        python3 \
        procps \
        tzdata \
        ca-certificates

ENV TZ=Asia/Shanghai \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

COPY file/* /app/

WORKDIR /app

RUN chmod +x start.sh backup.sh restore.sh restart.sh renew.sh

EXPOSE 443 8008

ENTRYPOINT ["/app/start.sh"]
