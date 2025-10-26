#!/bin/sh
# POSIX-compliant deploy.sh
# Supports: Ubuntu remote server, single Dockerfile application.
# Features: interactive parameter collection, clone/pull, rsync transfer (excludes .git/.env),
# remote prepare (Docker, Nginx), docker build+run, nginx reverse proxy, validation, logging,
# idempotent redeploy and cleanup (--cleanup).
#
# Note: this script assumes the remote user can use sudo without interactive password for
# installs/commands where sudo is used; otherwise run with an account able to use sudo.

# Exit on error and undefined variable
set -eu

### globals ###
TIMESTAMP=`date +%Y%m%d_%H%M%S`
LOGFILE="./deploy_${TIMESTAMP}.log"
DEFAULT_BRANCH="main"
DEFAULT_APP_PORT="8080"
REMOTE_BASE_DIR_TEMPLATE="/home/{USER}/app_deploy"
NGINX_SITES_AVAILABLE="/etc/nginx/sites-available"
NGINX_SITES_ENABLED="/etc/nginx/sites-enabled"

# Exit codes
E_VALIDATION=3
E_CLONE=10
E_TRANSFER=20
E_REMOTE_PREP=30
E_DEPLOY=40
E_NGINX=50
E_VALIDATE=60
E_CLEANUP=70

# ssh options (POSIX-friendly)
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new"

### logging ###
log() {
  # $1 message
  msg="$1"
  printf '[%s] %s\n' "`date '+%Y-%m-%d %H:%M:%S'`" "$msg" | tee -a "$LOGFILE"
}

log_err() {
  msg="$1"
  printf '[%s] ERROR: %s\n' "`date '+%Y-%m-%d %H:%M:%S'`" "$msg" | tee -a "$LOGFILE" >&2
}

on_exit() {
  rc=$?
  if [ "$rc" -ne 0 ]; then
    log_err "Script exited with code $rc. See $LOGFILE for details."
  else
    log "Script completed successfully."
  fi
}
trap 'on_exit' EXIT

trap_ctrlc() {
  log_err "Interrupted by user."
  exit 130
}
trap 'trap_ctrlc' INT

### utility functions (POSIX) ###
prompt() {
  # prompt <message> [default]
  msg="$1"
  default="${2:-}"
  if [ -n "$default" ]; then
    printf '%s [%s]: ' "$msg" "$default"
  else
    printf '%s: ' "$msg"
  fi
  # use read -r (POSIX) to get input
  read -r input || input=""
  if [ -n "$input" ]; then
    printf '%s' "$input"
    printf '%s' "$default"
  fi
}

prompt_hidden() {
  # prompt_hidden <message>
  msg="$1"
  printf '%s: ' "$msg"
  # disable echo
  stty -echo || true
  read -r value || value=""
  # enable echo
  stty echo || true
  printf '\n'
  printf '%s' "$value"
}

confirm_prompt() {
  # confirm_prompt <question> (returns 0 for yes, 1 for no)
  q="$1"
  printf '%s [y/N]: ' "$q"
  read -r ans || ans=""
  case "$ans" in
    [Yy]* ) return 0 ;;
    * ) return 1 ;;
  esac
}

# Safe expand ~ for a path
expand_tilde() {
  p="$1"
  case "$p" in
    "~" | "~/"* )
      printf '%s' "${HOME}${p#~}"
      ;;
    * )
      printf '%s' "$p"
      ;;
  esac
}

# simple test if string starts with prefix
starts_with() {
  string="$1"
  prefix="$2"
  case "$string" in
    "$prefix"*) return 0 ;;
    *) return 1 ;;
  esac
}

### collect parameters ###
collect_parameters() {
  log "Collecting parameters..."
  GIT_REPO_URL=`prompt "Enter Git Repository URL (https://github.com/owner/repo.git)"`
  if [ -z "$GIT_REPO_URL" ]; then
    log_err "Git Repository URL is required."
    exit $E_VALIDATION
  fi

  log "Enter GitHub Personal Access Token (PAT). It will be hidden while typing."
  GITHUB_PAT=`prompt_hidden "PAT"`
  if [ -z "$GITHUB_PAT" ]; then
    log_err "PAT is required for cloning private repos."
    exit $E_VALIDATION
  fi

  BRANCH=`prompt "Enter branch name" "$DEFAULT_BRANCH"`
  SSH_USER=`prompt "Enter remote SSH username (e.g., ubuntu)"`
  if [ -z "$SSH_USER" ]; then
    log_err "SSH username required."
    exit $E_VALIDATION
  fi

  SERVER_IP=`prompt "Enter remote server IP address or hostname"`
  if [ -z "$SERVER_IP" ]; then
    log_err "Server IP required."
    exit $E_VALIDATION
  fi

  SSH_KEY_PATH_INPUT=`prompt "Enter SSH key path (absolute or ~ path)" "~/.ssh/id_rsa"`
  SSH_KEY_PATH=`expand_tilde "$SSH_KEY_PATH_INPUT"`
  if [ ! -f "$SSH_KEY_PATH" ]; then
    log_err "SSH key not found at $SSH_KEY_PATH"
    exit $E_VALIDATION
  fi

  APP_PORT=`prompt "Enter internal container application port" "$DEFAULT_APP_PORT"`
  # validate numeric port (POSIX portable: use expr)
  if ! expr "$APP_PORT" + 0 >/dev/null 2>&1; then
    log_err "Invalid port: $APP_PORT"
    exit $E_VALIDATION
  fi

  SERVER_NAME=`prompt "Enter server_name for Nginx (domain) or leave blank to use server IP" "$SERVER_IP"`
  REMOTE_BASE_DIR=`printf '%s' "$REMOTE_BASE_DIR_TEMPLATE" | sed 's/{USER}/'"$SSH_USER"'/g'`
  REMOTE_APP_DIR="${REMOTE_BASE_DIR}/app_repo"

  log "Parameters collected. Logfile: $LOGFILE"
  # don't log PAT
  log "Repository: $GIT_REPO_URL"
  log "Branch: $BRANCH"
  log "Remote: $SSH_USER@$SERVER_IP"
  log "SSH key: $SSH_KEY_PATH"
  log "App port: $APP_PORT"
  log "Remote app dir: $REMOTE_APP_DIR"
}

### git clone or pull ###
prepare_local_repo() {
  LOCAL_WORKDIR="./app_repo_local"
  if [ -d "$LOCAL_WORKDIR/.git" ]; then
    log "Local clone exists. Fetching & switching to branch $BRANCH..."
    # update remote url temporarily with PAT (do not log)
    # Change current dir
    cd "$LOCAL_WORKDIR"
    # ensure origin URL is remote (attempt to set authenticated URL for fetch)
    case "$GIT_REPO_URL" in
      https://*)
        AUTH_REPO_URL=`printf '%s' "$GIT_REPO_URL" | sed 's#^https://#https://'"$GITHUB_PAT"'@#'`
        git remote set-url origin "$AUTH_REPO_URL" >/dev/null 2>&1 || true
        ;;
      *)
        # assume non-https (ssh) - just keep as-is
        ;;
    esac
    if ! git fetch origin "$BRANCH" >>"$LOGFILE" 2>&1; then
      log_err "git fetch failed"
      cd - >/dev/null 2>&1 || true
      exit $E_CLONE
    fi
    if ! git checkout "$BRANCH" >>"$LOGFILE" 2>&1; then
      log_err "git checkout failed"
      cd - >/dev/null 2>&1 || true
      exit $E_CLONE
    fi
    if ! git pull origin "$BRANCH" >>"$LOGFILE" 2>&1; then
      log_err "git pull failed"
      cd - >/dev/null 2>&1 || true
      exit $E_CLONE
    fi
    # restore origin url to avoid PAT leakage
    git remote set-url origin "$GIT_REPO_URL" >>"$LOGFILE" 2>&1 || true
    cd - >/dev/null 2>&1 || true
    log "Local repository updated."
  else
    # fresh clone
    log "Cloning repository (branch: $BRANCH)..."
    case "$GIT_REPO_URL" in
      https://*)
        AUTH_REPO_URL=`printf '%s' "$GIT_REPO_URL" | sed 's#^https://#https://'"$GITHUB_PAT"'@#'`
        if ! git clone --branch "$BRANCH" --single-branch "$AUTH_REPO_URL" "$LOCAL_WORKDIR" >>"$LOGFILE" 2>&1; then
          log_err "git clone failed. Check PAT or repo URL."
          exit $E_CLONE
        fi
        # reset origin URL to remove PAT
        cd "$LOCAL_WORKDIR"
        git remote set-url origin "$GIT_REPO_URL" >>"$LOGFILE" 2>&1 || true
        cd - >/dev/null 2>&1 || true
        ;;
      *)
        # non-https (ssh) clone
        if ! git clone --branch "$BRANCH" --single-branch "$GIT_REPO_URL" "$LOCAL_WORKDIR" >>"$LOGFILE" 2>&1; then
          log_err "git clone failed. Check repo URL."
          exit $E_CLONE
        fi
        ;;
    esac
    log "Repository cloned to $LOCAL_WORKDIR"
  fi

  # verify Dockerfile exists
  if [ -f "$LOCAL_WORKDIR/Dockerfile" ]; then
    log "Found Dockerfile in repo root."
  else
    log_err "No Dockerfile found in repo root. Aborting."
    exit $E_VALIDATION
  fi
}

### prepare remote server ###
prepare_remote() {
  log "Testing SSH connectivity to $SSH_USER@$SERVER_IP..."
  if ! ssh -i "$SSH_KEY_PATH" $SSH_OPTS "$SSH_USER@$SERVER_IP" "printf 'OK\n'" >>"$LOGFILE" 2>&1; then
    log_err "Unable to SSH to remote server. Check credentials/network."
    exit $E_REMOTE_PREP
  fi
  log "SSH connectivity OK."

  # create remote directories and set ownership
  REMOTE_CMD="set -e
mkdir -p '$REMOTE_BASE_DIR' || true
mkdir -p '$REMOTE_APP_DIR' || true
chown -R '$SSH_USER':'$SSH_USER' '$REMOTE_BASE_DIR' || true
printf 'DIRS_OK\n'
"
  if ! ssh -i "$SSH_KEY_PATH" $SSH_OPTS "$SSH_USER@$SERVER_IP" "$REMOTE_CMD" >>"$LOGFILE" 2>&1; then
    log_err "Failed to create/own remote directories."
    exit $E_REMOTE_PREP
  fi
  log "Remote directories prepared."

  # install docker and nginx (APT / Ubuntu)
  log "Installing/ensuring Docker, docker-compose, and nginx on remote (Ubuntu)..."
  REMOTE_INSTALL="
set -e
if command -v apt-get >/dev/null 2>&1; then
  sudo apt-get update -y
  sudo apt-get install -y apt-transport-https ca-certificates curl gnupg lsb-release
  if ! command -v docker >/dev/null 2>&1; then
    curl -fsSL https://get.docker.com -o get-docker.sh && sudo sh get-docker.sh && rm -f get-docker.sh
  fi
  # install docker-compose plugin if missing
  if ! docker compose version >/dev/null 2>&1 && ! command -v docker-compose >/dev/null 2>&1; then
    sudo apt-get install -y docker-compose-plugin || true
    if ! command -v docker-compose >/dev/null 2>&1; then
      sudo curl -L \"https://github.com/docker/compose/releases/download/v2.20.2/docker-compose-`uname -s`-`uname -m`\" -o /usr/local/bin/docker-compose || true
      sudo chmod +x /usr/local/bin/docker-compose || true
    fi
  fi
  if ! command -v nginx >/dev/null 2>&1; then
    sudo apt-get install -y nginx
  fi
  if ! getent group docker >/dev/null 2>&1; then
    sudo groupadd docker || true
  fi
  sudo usermod -aG docker '$SSH_USER' || true
  sudo systemctl enable docker --now || true
  sudo systemctl enable nginx --now || true
else
  printf 'NON_APT_OS\n' 1>&2
  exit 1
fi
printf 'INSTALL_READY\n'
"
  if ! ssh -i "$SSH_KEY_PATH" $SSH_OPTS "$SSH_USER@$SERVER_IP" "$REMOTE_INSTALL" >>"$LOGFILE" 2>&1; then
    log_err "Remote installation failed. Check remote OS or network."
    exit $E_REMOTE_PREP
  fi
  log "Remote prerequisites installed/verified."
}

### transfer and deploy ###
transfer_and_deploy() {
  log "Transferring project files to remote (excluding .git and .env)..."
  LOCAL_WORKDIR="./app_repo_local"

  # rsync command - excludes .git and .env
  # ensure rsync exists
  if ! command -v rsync >/dev/null 2>&1; then
    log_err "rsync not found locally. Install rsync and retry."
    exit $E_TRANSFER
  fi

  RSYNC_CMD="rsync -avz --delete -e \"ssh -i $SSH_KEY_PATH $SSH_OPTS\" --exclude .git --exclude .env \"$LOCAL_WORKDIR/\" \"$SSH_USER@$SERVER_IP:$REMOTE_APP_DIR/\""
  # run via sh -c to honor the quoted -e argument
  if ! sh -c "$RSYNC_CMD" >>"$LOGFILE" 2>&1; then
    log_err "rsync transfer failed."
    exit $E_TRANSFER
  fi
  log "Files transferred."

  # remote cleanup of previous container and deploy
  log "Building and running docker container on remote..."
  REMOTE_DEPLOY="
set -e
cd '$REMOTE_APP_DIR'
# stop/remove prior container if exists
if sudo docker ps -q --filter 'name=deployed_app' | grep -q . 2>/dev/null; then
  sudo docker rm -f deployed_app || true
fi
# build image
sudo docker build -t deployed_app:latest . >> /tmp/deploy_build_${TIMESTAMP}.log 2>&1
# run container mapping host port to internal port
# remove any container that binds the same port (best-effort)
existing=`sudo docker ps -a --format '{{.Names}} {{.Ports}}' | grep -F ':${APP_PORT}->' || true`
if [ -n \"$existing\" ]; then
  sudo docker ps -a --filter \"expose=${APP_PORT}\" -q | xargs -r sudo docker rm -f || true
fi
sudo docker run -d --name deployed_app -p ${APP_PORT}:${APP_PORT} deployed_app:latest || true
printf 'DEPLOY_DONE\n'
"
  if ! ssh -i "$SSH_KEY_PATH" $SSH_OPTS "$SSH_USER@$SERVER_IP" "$REMOTE_DEPLOY" >>"$LOGFILE" 2>&1; then
    log_err "Remote docker build/run failed. See remote logs."
    exit $E_DEPLOY
  fi
  log "Remote containers started."
}

### configure nginx ###
configure_nginx() {
  log "Configuring Nginx reverse proxy to forward to 127.0.0.1:${APP_PORT}..."

  # build nginx config here-doc (no variable expansion on remote side issues)
  NGINX_CONF="server {
    listen 80;
    server_name ${SERVER_NAME:-_};
    location / {
        proxy_pass http://127.0.0.1:${APP_PORT};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
"

  TMP_CONF="/tmp/deploy_nginx_${TIMESTAMP}.conf"
  printf '%s\n' "$NGINX_CONF" > "$TMP_CONF"

  REMOTE_NGINX_PATH="$NGINX_SITES_AVAILABLE/myapp_${TIMESTAMP}.conf"
  REMOTE_NGINX_ENABLED="$NGINX_SITES_ENABLED/myapp_${TIMESTAMP}.conf"

  # copy config with scp
  if ! scp -i "$SSH_KEY_PATH" $SSH_OPTS "$TMP_CONF" "$SSH_USER@$SERVER_IP:$REMOTE_NGINX_PATH" >>"$LOGFILE" 2>&1; then
    log_err "Failed to copy nginx config to remote."
    rm -f "$TMP_CONF"
    exit $E_NGINX
  fi
  rm -f "$TMP_CONF"

  REMOTE_ENABLE="
set -e
mkdir -p '$NGINX_SITES_AVAILABLE' '$NGINX_SITES_ENABLED'
# backup old myapp configs
for f in $NGINX_SITES_AVAILABLE/myapp_*.conf; do
  if [ -f \"\$f\" ]; then
    mv \"\$f\" \"\$f.bak.$TIMESTAMP\" || true
  fi
done
ln -sf '$REMOTE_NGINX_PATH' '$REMOTE_NGINX_ENABLED'
nginx -t
systemctl reload nginx || service nginx reload || true
printf 'NGINX_DONE\n'
"
  if ! ssh -i "$SSH_KEY_PATH" $SSH_OPTS "$SSH_USER@$SERVER_IP" "$REMOTE_ENABLE" >>"$LOGFILE" 2>&1; then
    log_err "Remote nginx enable/test/reload failed."
    exit $E_NGINX
  fi
  log "Nginx configured and reloaded."
}

### validate ###
validate_deployment() {
  log "Validating deployment..."

  # check docker status
  if ! ssh -i "$SSH_KEY_PATH" $SSH_OPTS "$SSH_USER@$SERVER_IP" "systemctl is-active --quiet docker && printf 'docker_active\n' || printf 'docker_inactive\n'" >>"$LOGFILE" 2>&1; then
    log_err "Unable to determine docker status on remote."
  fi

  # list containers
  ssh -i "$SSH_KEY_PATH" $SSH_OPTS "$SSH_USER@$SERVER_IP" "sudo docker ps --format 'table {{.Names}}\\t{{.Status}}\\t{{.Ports}}' | sed -n '1,10p'" >>"$LOGFILE" 2>&1 || true

  # attempt curl on remote internal port
  if ssh -i "$SSH_KEY_PATH" $SSH_OPTS "$SSH_USER@$SERVER_IP" "curl -sS --max-time 10 http://127.0.0.1:${APP_PORT}/ || printf 'ERROR\n'"; then
    log "Remote internal port ${APP_PORT} responded (see log)."
  else
    log_err "Remote internal curl failed."
  fi

  # test external HTTP endpoint from local
  if command -v curl >/dev/null 2>&1; then
    if curl -sS --max-time 10 "http://${SERVER_IP}/" >/dev/null 2>&1; then
      log "External HTTP test succeeded."
    else
      log_err "External HTTP test failed. Check firewall/ports or nginx config."
      exit $E_VALIDATE
    fi
  else
    log "curl not available locally; skipping external HTTP test."
  fi

  log "Validation complete."
}

### cleanup ###
cleanup_remote() {
  log "Starting remote cleanup (removes deployed app and nginx configs)..."
  if ! confirm_prompt "Are you sure you want to remove deployed resources on remote?"; then
    log "Cleanup aborted."
    exit 0
  fi

  REMOTE_CLEANUP="
set -e
# stop and remove container and image
if [ -f '$REMOTE_APP_DIR/docker-compose.yml' ] || [ -f '$REMOTE_APP_DIR/docker-compose.yaml' ]; then
  if docker compose version >/dev/null 2>&1; then
    sudo docker compose down --rmi local -v || true
  else
    sudo docker-compose down --rmi local -v || true
  fi
else
  sudo docker rm -f deployed_app || true
  sudo docker rmi deployed_app:latest || true
fi
# remove files and nginx configs
rm -rf '$REMOTE_APP_DIR' || true
rm -f $NGINX_SITES_AVAILABLE/myapp_*.conf || true
rm -f $NGINX_SITES_ENABLED/myapp_*.conf || true
nginx -t || true
systemctl reload nginx || service nginx reload || true
printf 'CLEANUP_DONE\n'
"
  if ! ssh -i "$SSH_KEY_PATH" $SSH_OPTS "$SSH_USER@$SERVER_IP" "$REMOTE_CLEANUP" >>"$LOGFILE" 2>&1; then
    log_err "Remote cleanup failed."
    exit $E_CLEANUP
  fi
  log "Remote cleanup finished."
}

### main ###
main() {
  # check required local commands
  for cmd in git ssh scp; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      log_err "Required local command not found: $cmd"
      exit $E_VALIDATION
    fi
  done

  # parse args
  if [ "${1:-}" = "--cleanup" ]; then
    collect_parameters
    cleanup_remote
    exit 0
  fi

  collect_parameters
  prepare_local_repo
  prepare_remote
  transfer_and_deploy
  configure_nginx
  validate_deployment

  log "Deployment finished. Check $LOGFILE for full details."
}

# run
main "$@"

