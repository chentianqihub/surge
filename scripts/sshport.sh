#!/bin/bash

# ==========================================
# SSH 安全配置强化脚本
# ==========================================
set -e

# 定义颜色输出
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m' # 恢复默认颜色

# 检查是否为 root 用户
if [ "$EUID" -ne 0 ]; then
  echo -e "${RED}❌ 请以 root 用户运行此脚本（或使用 sudo -i）${NC}"
  exit 1
fi

# 初始化变量和备份路径
CONFIG_FILE="/etc/ssh/sshd_config"
BACKUP_FILE="${CONFIG_FILE}.bak_$(date +%F_%T)"

# 自动识别 SSH 服务名称 (Debian/Ubuntu 默认为 ssh, CentOS/RHEL 默认为 sshd)
if systemctl is-active --quiet sshd || systemctl is-enabled --quiet sshd; then
  SSH_SERVICE="sshd"
else
  SSH_SERVICE="ssh"
fi

# ==========================================
# 1. 交互收集配置信息
# ==========================================
echo -e "${CYAN}=== SSH 安全配置向导 ===${NC}"

# 获取并验证新端口
while true; do
  read -r -ep "请输入新的 SSH 端口号 (1025-65535): " NEW_PORT
  if [[ "$NEW_PORT" =~ ^[0-9]+$ ]] && [ "$NEW_PORT" -ge 1025 ] && [ "$NEW_PORT" -le 65535 ]; then
    break
  else
    echo -e "${RED}❌ 端口号无效，请输入 1025 到 65535 之间的数字！${NC}"
  fi
done

# 获取其他配置（默认为 N）
read -r -ep "是否禁用 root 用户远程登录？[y/N]: (默认:N)" DISABLE_ROOT
DISABLE_ROOT=${DISABLE_ROOT:-N}

read -r -ep "是否禁用密码登录（仅允许密钥登录）？[y/N]: (默认:N)" DISABLE_PASSWORD
DISABLE_PASSWORD=${DISABLE_PASSWORD:-N}

# 安全防护：如果选择禁用密码，给出严重警告
if [[ "$DISABLE_PASSWORD" =~ ^[Yy]$ ]]; then
  echo -e "${YELLOW}⚠️ 警告：您选择了【禁用密码登录】！${NC}"
  echo -e "${YELLOW}如果尚未在客户端配置好 SSH 公钥，您将被永久锁在服务器外！${NC}"
  read -r -ep "确认已配置好密钥并继续操作吗？[y/N]: (默认:N)" CONFIRM_KEY
  CONFIRM_KEY=${CONFIRM_KEY:-N}
  if [[ ! "$CONFIRM_KEY" =~ ^[Yy]$ ]]; then
    echo -e "${GREEN}已取消操作，请配置好密钥后再试。${NC}"
    exit 0
  fi
fi

# ==========================================
# 2. 执行配置修改
# ==========================================
echo -e "\n${CYAN}📝 备份配置文件到: $BACKUP_FILE${NC}"
cp -a "$CONFIG_FILE" "$BACKUP_FILE"

# 优雅的配置修改函数
# 特性：自动删除旧的注释/生效行，安全地追加到文件末尾（如果存在 Match 块，则插入到 Match 前面）
update_sshd_config() {
  local param="$1"
  local value="$2"
  
  # 删除已有的行（忽略大小写和注释）
  sed -i -E "/^[[:space:]]*#?[[:space:]]*${param}[[:space:]]+/Id" "$CONFIG_FILE"
  
  # 避免将全局配置写在 Match 块内部导致只对局部生效
  if grep -qi "^Match" "$CONFIG_FILE"; then
    sed -i "/^[[:space:]]*[mM][aA][tT][cC][hH]/i ${param} ${value}" "$CONFIG_FILE"
  else
    echo "${param} ${value}" >> "$CONFIG_FILE"
  fi
}

echo -e "${CYAN}🔧 正在修改 $CONFIG_FILE...${NC}"

# 执行配置更新
update_sshd_config "Port" "$NEW_PORT"

if [[ "$DISABLE_ROOT" =~ ^[Yy]$ ]]; then
  update_sshd_config "PermitRootLogin" "no"
fi

if [[ "$DISABLE_PASSWORD" =~ ^[Yy]$ ]]; then
  update_sshd_config "PasswordAuthentication" "no"
fi

# ==========================================
# 3. 防火墙与 SELinux 配置
# ==========================================
# 适配 UFW (Ubuntu/Debian)
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  echo -e "${CYAN}🛡 配置 UFW 防火墙放行端口 $NEW_PORT...${NC}"
  ufw allow "$NEW_PORT"/tcp >/dev/null
# 适配 Firewalld (CentOS/RHEL)
elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
  echo -e "${CYAN}🛡 配置 Firewalld 防火墙放行端口 $NEW_PORT...${NC}"
  firewall-cmd --permanent --add-port="${NEW_PORT}/tcp" >/dev/null
  firewall-cmd --reload >/dev/null
else
  echo -e "${YELLOW}⚠️ 未检测到活动的 UFW 或 Firewalld。请务必检查您的云服务器安全组/网络防火墙已放行 $NEW_PORT 端口！${NC}"
fi

# 适配 SELinux (RHEL/CentOS 系修改端口必备，否则 SSH 无法启动)
if command -v semanage >/dev/null 2>&1 && sestatus | grep -q "SELinux status:.*enabled"; then
  echo -e "${CYAN}🛡 配置 SELinux 允许 SSH 使用端口 $NEW_PORT...${NC}"
  semanage port -m -t ssh_port_t -p tcp "$NEW_PORT" 2>/dev/null || semanage port -a -t ssh_port_t -p tcp "$NEW_PORT"
fi

# ==========================================
# 4. 语法检查与服务重启
# ==========================================
echo -e "${CYAN}🔍 检查配置文件语法...${NC}"
if ! sshd -t; then
  echo -e "${RED}❌ 配置文件存在语法错误！正在自动还原备份...${NC}"
  cp -a "$BACKUP_FILE" "$CONFIG_FILE"
  echo -e "${GREEN}✅ 还原成功，服务未受影响。${NC}"
  exit 1
fi

echo -e "${CYAN}🔄 重启 SSH 服务 ($SSH_SERVICE)...${NC}"
if systemctl restart "$SSH_SERVICE"; then
  echo -e "${GREEN}✅ SSH 服务重启成功！${NC}"
else
  # 极端情况兜底
  echo -e "${RED}❌ SSH 重启失败！还原原始配置并尝试再次重启...${NC}"
  cp -a "$BACKUP_FILE" "$CONFIG_FILE"
  systemctl restart "$SSH_SERVICE"
  exit 1
fi

# ==========================================
# 5. 结果展示
# ==========================================
echo -e "\n${GREEN}==========================================${NC}"
echo -e "${GREEN}🎉 SSH 安全配置已圆满完成！${NC}"
echo -e "${GREEN}==========================================${NC}"
echo -e "➡️  请使用以下命令测试新的连接:\n"
echo -e "   ${CYAN}ssh -p $NEW_PORT ${SUDO_USER:-$(whoami)}@$(hostname -I | awk '{print $1}')${NC}\n"

if [[ "$DISABLE_ROOT" =~ ^[Yy]$ ]]; then
  echo -e "🔒 ${YELLOW}root 用户远程登录: 已禁用${NC}"
fi
if [[ "$DISABLE_PASSWORD" =~ ^[Yy]$ ]]; then
  echo -e "🔒 ${YELLOW}密码验证登录: 已禁用 (仅限密钥登录)${NC}"
fi

echo -e "\n${RED}⚠️ 请勿立即关闭当前终端窗口！${NC}"
echo -e "请新开一个终端窗口尝试连接，确保连接成功后再关闭当前窗口。"
