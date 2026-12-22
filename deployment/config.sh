# Shared settings and helpers for create.sh and cluster.sh. Works with macOS bash 3.2.
# Only instances tagged Project=cs6650-a1 are ever touched.

export AWS_PROFILE="${AWS_PROFILE:-skitrak}"
export AWS_PAGER=""
REGION="${A1_REGION:-us-east-2}"                 # assignment says us-west-2; the skitrak account is denied there
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.micro}"
SSH_KEY="${SSH_KEY:-$HOME/Downloads/skitrak-server.pem}"
SSH_USER=ec2-user
KEY_NAME="${KEY_NAME:-}"                       # empty: reuse the key pair your instances already use
SG_NAME=cs6650-a1-sg
PROJECT=cs6650-a1

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$DIR")"
ENV_FILE="$DIR/a1.local.env"                     # rewritten with the current IPs

aws_() { aws --region "$REGION" "$@"; }
say() { printf '%s\n' "$*"; }
die() { printf '%s\n' "$*" >&2; exit 2; }

check_tools() {
    local t
    for t in aws ssh scp ssh-keygen curl; do
        command -v "$t" >/dev/null 2>&1 || die "Missing command: $t"
    done
    aws_ sts get-caller-identity >/dev/null || die "AWS CLI is not logged in (profile: $AWS_PROFILE)."
    [ -r "$SSH_KEY" ] || die "SSH key not found: $SSH_KEY (set SSH_KEY=/path/to/key.pem)"
}

# Instance id for a role (server or client); empty when there is none.
find_id() {
    local ids
    ids=$(aws_ ec2 describe-instances --filters "Name=tag:Project,Values=$PROJECT" "Name=tag:Role,Values=$1" \
        "Name=instance-state-name,Values=pending,running,stopping,stopped" \
        --query 'Reservations[].Instances[].InstanceId' --output text) || die "describe-instances failed"
    [ "$ids" = None ] && ids=''
    set -- $ids
    [ $# -le 1 ] || die "Found more than one instance with the same role: $ids (check the EC2 console)"
    printf '%s' "${1:-}"
}

load_ids() {
    SERVER_ID=$(find_id server) || exit 2
    CLIENT_ID=$(find_id client) || exit 2
    [ -n "$SERVER_ID" ] || die "No A1 server instance in $REGION. Run ./create.sh first."
    ALL_IDS="$SERVER_ID $CLIENT_ID"
}

field() {
    local v
    v=$(aws_ ec2 describe-instances --instance-ids "$1" --query "Reservations[0].Instances[0].$2" --output text) ||
        die "describe-instances failed for $1"
    [ "$v" = None ] && v=''
    printf '%s' "$v"
}

# Allow SSH and Tomcat from this computer's current public IP, and Tomcat between the two instances.
allow() {
    local out
    if ! out=$(aws_ ec2 authorize-security-group-ingress --group-id "$SG_ID" "$@" 2>&1); then
        case "$out" in
            *InvalidPermission.Duplicate*) ;;
            *) die "$out" ;;
        esac
    fi
}

open_ports() {
    SG_ID=$(aws_ ec2 describe-security-groups --filters "Name=group-name,Values=$SG_NAME" \
        --query 'SecurityGroups[0].GroupId' --output text) || die "describe-security-groups failed"
    if [ -z "$SG_ID" ] || [ "$SG_ID" = None ]; then
        SG_ID=$(aws_ ec2 create-security-group --group-name "$SG_NAME" --description "CS6650 A1" \
            --query GroupId --output text) || die "create-security-group failed"
        say "Created security group $SG_NAME ($SG_ID)"
    fi
    local my_ip
    my_ip=$(curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]') || die "Cannot read your public IP"
    case "$my_ip" in
        *[!0-9.]*|'') die "Unexpected public IP answer: $my_ip" ;;
    esac
    allow --protocol tcp --port 22 --cidr "$my_ip/32"
    allow --protocol tcp --port 8080 --cidr "$my_ip/32"
    allow --protocol tcp --port 8080 --source-group "$SG_ID"
    say "Ports 22 and 8080 are open to your IP $my_ip."
}

# Read the current IPs from AWS and save them.
write_env() {
    SERVER_IP=$(field "$SERVER_ID" PublicIpAddress) || exit 2
    SERVER_PRIVATE_IP=$(field "$SERVER_ID" PrivateIpAddress) || exit 2
    CLIENT_IP=''
    if [ -n "$CLIENT_ID" ]; then CLIENT_IP=$(field "$CLIENT_ID" PublicIpAddress) || exit 2; fi
    cat > "$ENV_FILE" <<ENV
SERVER_IP=$SERVER_IP
SERVER_PRIVATE_IP=$SERVER_PRIVATE_IP
CLIENT_IP=$CLIENT_IP
ENV
    say "Saved IPs to $ENV_FILE"
    sed 's/^/  /' "$ENV_FILE"
}

SSH_OPTS=(-i "$SSH_KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
remote() { local host=$1; shift; ssh "${SSH_OPTS[@]}" "$SSH_USER@$host" "$@"; }

wait_ssh() {
    local i
    say "Waiting for SSH on $1 ..."
    for i in $(seq 1 40); do
        remote "$1" true </dev/null >/dev/null 2>&1 && return 0
        sleep 5
    done
    die "Cannot SSH to $1. Check the key ($SSH_KEY) and that your IP has not changed (VPN?)."
}

wait_health() {
    local i
    say "Waiting for http://$SERVER_IP:8080/ski-servlet/health ..."
    for i in $(seq 1 36); do
        if curl -fsS --max-time 5 "http://$SERVER_IP:8080/ski-servlet/health" >/dev/null 2>&1; then
            say "Server is healthy."
            return 0
        fi
        sleep 5
    done
    die "Server is not healthy. Run ./cluster.sh deploy, or check: sudo journalctl -u tomcat9"
}

print_run_commands() {
    say ""
    say "Run the client from this computer:"
    say "  cd $ROOT/client-part2"
    say "  mvn compile exec:java -Dexec.mainClass=IngestPath -Dexec.args=\"$SERVER_IP 300 sync\""
    if [ -n "$CLIENT_IP" ]; then
        say ""
        say "Or run it on the client instance (uses the server's private IP):"
        say "  ssh -i \"$SSH_KEY\" $SSH_USER@$CLIENT_IP"
        say "  cd client-part2"
        say "  mvn compile exec:java -Dexec.mainClass=IngestPath -Dexec.args=\"$SERVER_PRIVATE_IP 300 sync\""
    fi
    say ""
    say "When you are done: $DIR/cluster.sh stop"
}
