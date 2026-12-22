#!/usr/bin/env bash
# Creates the CS6650 A1 instances (default region us-east-2) and deploys the code.
#
#   ./create.sh                     server + client (both t3.micro); asks before creating
#   WITH_CLIENT=false ./create.sh   server only (all the assignment requires)
#   DRY_RUN=true ./create.sh        read-only: show what would be created
#
# Safe to run again: an instance that already exists is reused, never duplicated. Nothing is terminated.
# Before creating anything it checks every permission it needs (AWS --dry-run) and lists what is missing.
# Options: INSTANCE_TYPE, A1_REGION, SSH_KEY, KEY_NAME, AWS_PROFILE (default skitrak), AMI_ID.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.sh"

WITH_CLIENT="${WITH_CLIENT:-true}"
TOMCAT_VERSION=9.0.125
MAVEN_VERSION=3.9.11

check_tools
command -v mvn >/dev/null 2>&1 || die "Missing command: mvn"

ROLES=server
[ "$WITH_CLIENT" = true ] && ROLES="server client"

NEW_ROLES=''
for role in $ROLES; do
    id=$(find_id "$role")
    if [ -n "$id" ]; then say "$role already exists: $id"; else NEW_ROLES="$NEW_ROLES $role"; fi
done

say "Region: $REGION | type: $INSTANCE_TYPE | profile: $AWS_PROFILE | to create:${NEW_ROLES:- nothing}"

# Key pair: reuse the one the other instances in this region use (your .pem already opens them).
IMPORT_KEY=false
if [ -z "$KEY_NAME" ]; then
    used=$(aws_ ec2 describe-instances --query 'Reservations[].Instances[].KeyName' --output text |
        tr '\t' '\n' | sed -e '/^None$/d' -e '/^$/d' | sort -u)
    pem_name=$(basename "$SSH_KEY" .pem)
    if grep -qxF -- "$pem_name" <<<"$used"; then
        KEY_NAME=$pem_name
    elif [ -z "$used" ]; then
        KEY_NAME=$PROJECT-key
        aws_ ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null 2>&1 || IMPORT_KEY=true
    elif [ "$(printf '%s\n' "$used" | wc -l | tr -d ' ')" = 1 ]; then
        KEY_NAME=$used
    else
        die "Several key pairs are in use: $(echo $used). Choose the one for $SSH_KEY: KEY_NAME=<name> ./create.sh"
    fi
fi
say "Key pair: $KEY_NAME (private key: $SSH_KEY)"

AMI_ID="${AMI_ID:-}"
if [ -z "$AMI_ID" ] && [ -n "$NEW_ROLES" ]; then
    AMI_ID=$(aws_ ec2 describe-images --owners amazon \
        --filters "Name=name,Values=al2023-ami-2023.*-x86_64" "Name=state,Values=available" \
        --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text) || die "describe-images failed"
    [ -n "$AMI_ID" ] && [ "$AMI_ID" != None ] || die "No Amazon Linux 2023 image found (set AMI_ID=ami-...)"
    say "Image: $AMI_ID (Amazon Linux 2023)"
fi

# Ask AWS whether each action is allowed. With --dry-run nothing is created, changed, started or stopped.
MISSING=''
can() {
    local action=$1 out
    shift
    out=$(aws_ ec2 "$@" --dry-run 2>&1) || true
    case "$out" in
        *DryRunOperation*) ;;
        *UnauthorizedOperation*|*AccessDenied*) MISSING="$MISSING ec2:$action" ;;
        *) say "  could not check ec2:$action: $out" ;;
    esac
}

say "Checking permissions ..."
tmp_key=''
if [ "$IMPORT_KEY" = true ]; then
    tmp_key=$(mktemp)
    ssh-keygen -y -f "$SSH_KEY" > "$tmp_key" || die "Cannot read $SSH_KEY (try: chmod 400 \"$SSH_KEY\")"
    can ImportKeyPair import-key-pair --key-name "$KEY_NAME" --public-key-material "fileb://$tmp_key"
    rm -f "$tmp_key"
fi
if sg=$(aws_ ec2 describe-security-groups --filters "Name=group-name,Values=$SG_NAME" \
        --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null); then
    [ "$sg" = None ] && sg=''
    any_sg=$sg
    if [ -z "$sg" ]; then
        can CreateSecurityGroup create-security-group --group-name "$SG_NAME" --description "CS6650 A1"
        any_sg=$(aws_ ec2 describe-security-groups --query 'SecurityGroups[0].GroupId' --output text)
    fi
    if [ -n "$any_sg" ] && [ "$any_sg" != None ]; then
        can AuthorizeSecurityGroupIngress authorize-security-group-ingress --group-id "$any_sg" \
            --protocol tcp --port 8080 --cidr 203.0.113.1/32
    fi
else
    MISSING="$MISSING ec2:DescribeSecurityGroups"
fi
if [ -n "$NEW_ROLES" ]; then
    can "RunInstances(+CreateTags)" run-instances --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" \
        --key-name "$KEY_NAME" --count 1 \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Project,Value=$PROJECT}]"
fi
any_id=$(aws_ ec2 describe-instances --query 'Reservations[0].Instances[0].InstanceId' --output text)
if [ -n "$any_id" ] && [ "$any_id" != None ]; then
    can StartInstances start-instances --instance-ids "$any_id"
    can StopInstances stop-instances --instance-ids "$any_id"
fi
if [ -n "$MISSING" ]; then
    say ""
    say "Nothing was created. The AWS user of profile '$AWS_PROFILE' is not allowed to do:"
    for action in $MISSING; do say "  $action"; done
    exit 3
fi
say "All checked permissions are allowed."

if [ "${DRY_RUN:-false}" = true ]; then say "[dry-run] nothing was created or changed."; exit 0; fi
if [ -n "$NEW_ROLES" ]; then
    read -r -p "Create these instances? They cost money while running. (yes/no) " answer
    [ "$answer" = yes ] || die "Cancelled."
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Only when this region has no instances yet: register the public half of your .pem.
if [ "$IMPORT_KEY" = true ]; then
    ssh-keygen -y -f "$SSH_KEY" > "$TMP/key.pub" || die "Cannot read $SSH_KEY (try: chmod 400 \"$SSH_KEY\")"
    aws_ ec2 import-key-pair --key-name "$KEY_NAME" --public-key-material "fileb://$TMP/key.pub" >/dev/null
    say "Imported key pair $KEY_NAME"
fi

open_ports

# First-boot setup scripts.
cat > "$TMP/server.sh" <<SETUP
#!/bin/bash
set -euxo pipefail
dnf install -y java-11-amazon-corretto-headless tar gzip
cd /tmp
base=https://archive.apache.org/dist/tomcat/tomcat-9/v$TOMCAT_VERSION/bin
curl -fsSLO \$base/apache-tomcat-$TOMCAT_VERSION.tar.gz
curl -fsSLO \$base/apache-tomcat-$TOMCAT_VERSION.tar.gz.sha512
sha512sum -c apache-tomcat-$TOMCAT_VERSION.tar.gz.sha512
mkdir -p /opt/tomcat9
tar -xzf apache-tomcat-$TOMCAT_VERSION.tar.gz -C /opt/tomcat9 --strip-components=1
rm -rf /opt/tomcat9/webapps/*
useradd -r -s /sbin/nologin tomcat
chown -R tomcat:tomcat /opt/tomcat9
cat > /etc/systemd/system/tomcat9.service <<UNIT
[Unit]
Description=Tomcat 9
Wants=network-online.target
After=network-online.target

[Service]
User=tomcat
ExecStart=/opt/tomcat9/bin/catalina.sh run
Restart=on-failure
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now tomcat9
touch /var/tmp/a1-ready
SETUP

cat > "$TMP/client.sh" <<SETUP
#!/bin/bash
set -euxo pipefail
dnf install -y java-11-amazon-corretto-devel tar gzip
cd /tmp
base=https://archive.apache.org/dist/maven/maven-3/$MAVEN_VERSION/binaries
curl -fsSLO \$base/apache-maven-$MAVEN_VERSION-bin.tar.gz
curl -fsSLO \$base/apache-maven-$MAVEN_VERSION-bin.tar.gz.sha512
echo "\$(cat apache-maven-$MAVEN_VERSION-bin.tar.gz.sha512)  apache-maven-$MAVEN_VERSION-bin.tar.gz" | sha512sum -c -
mkdir -p /opt/maven
tar -xzf apache-maven-$MAVEN_VERSION-bin.tar.gz -C /opt/maven --strip-components=1
cat > /etc/profile.d/a1.sh <<'PROFILE'
export JAVA_HOME=/usr/lib/jvm/java-11-amazon-corretto.x86_64
export PATH=/opt/maven/bin:\$PATH
export MAVEN_OPTS=-Xmx600m
PROFILE
touch /var/tmp/a1-ready
SETUP

for role in $NEW_ROLES; do
    id=$(aws_ ec2 run-instances --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" --key-name "$KEY_NAME" \
        --security-group-ids "$SG_ID" --user-data "file://$TMP/$role.sh" --count 1 \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$PROJECT-$role},{Key=Project,Value=$PROJECT},{Key=Role,Value=$role}]" \
        --query 'Instances[0].InstanceId' --output text)
    say "Launched $role: $id"
done

load_ids
say "Waiting for the instances to run ..."
aws_ ec2 start-instances --instance-ids $ALL_IDS >/dev/null   # no-op unless one was stopped
aws_ ec2 wait instance-running --instance-ids $ALL_IDS
write_env

for ip in $SERVER_IP $CLIENT_IP; do
    wait_ssh "$ip"
    say "Installing software on $ip (a few minutes) ..."
    remote "$ip" 'sudo cloud-init status --wait >/dev/null 2>&1; test -f /var/tmp/a1-ready' </dev/null ||
        die "Setup failed on $ip. Log: sudo cat /var/log/cloud-init-output.log"
done

"$DIR/cluster.sh" deploy
