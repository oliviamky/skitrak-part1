#!/usr/bin/env bash
# Start, stop and redeploy the CS6650 A1 instances (created by ./create.sh).
#
#   ./cluster.sh start     start both, wait, read the new public IPs into a1.local.env, check the server
#   ./cluster.sh stop      stop both (asks first; -y skips the question)
#   ./cluster.sh status    state, type and IPs
#   ./cluster.sh ips       re-read the IPs; also re-opens the ports if your own IP changed
#   ./cluster.sh deploy    rebuild the WAR, deploy it, copy the client code to the client instance
#
# It never terminates anything. Stopped instances stop billing for compute; their disks still bill a little.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.sh"

cmd_status() {
    local id
    for id in $ALL_IDS; do
        say "$(aws_ ec2 describe-instances --instance-ids "$id" --query \
            'Reservations[0].Instances[0].[Tags[?Key==`Role`]|[0].Value,InstanceId,State.Name,InstanceType,PublicIpAddress,PrivateIpAddress]' \
            --output text)"
    done
}

cmd_start() {
    local id
    for id in $ALL_IDS; do
        if [ "$(field "$id" State.Name)" = stopping ]; then
            say "Waiting for $id to finish stopping ..."
            aws_ ec2 wait instance-stopped --instance-ids "$id"
        fi
    done
    say "Starting: $ALL_IDS"
    aws_ ec2 start-instances --instance-ids $ALL_IDS >/dev/null
    aws_ ec2 wait instance-running --instance-ids $ALL_IDS
    open_ports
    write_env
    wait_health
    print_run_commands
}

cmd_stop() {
    say "Will stop: $ALL_IDS"
    if [ "${1:-}" != -y ]; then
        read -r -p "Stop these instances? Public IPs change on the next start. (yes/no) " answer
        [ "$answer" = yes ] || die "Cancelled."
    fi
    aws_ ec2 stop-instances --instance-ids $ALL_IDS >/dev/null
    aws_ ec2 wait instance-stopped --instance-ids $ALL_IDS
    say "Stopped."
}

cmd_deploy() {
    command -v mvn >/dev/null 2>&1 || die "Missing command: mvn"
    open_ports
    write_env
    [ -n "$SERVER_IP" ] || die "The server is not running. Run ./cluster.sh start first."
    say "Building the WAR ..."
    mvn -q -B -f "$ROOT/Server/pom.xml" clean package
    wait_ssh "$SERVER_IP"
    scp "${SSH_OPTS[@]}" "$ROOT/Server/target/ski-servlet-1.0-SNAPSHOT.war" "$SSH_USER@$SERVER_IP:/tmp/ski-servlet.war"
    remote "$SERVER_IP" 'sudo install -o tomcat -g tomcat -m 644 /tmp/ski-servlet.war /opt/tomcat9/webapps/ski-servlet.war && sudo systemctl restart tomcat9' </dev/null
    wait_health
    if [ -n "$CLIENT_IP" ]; then
        wait_ssh "$CLIENT_IP"
        say "Copying the client code to the client instance ..."
        COPYFILE_DISABLE=1 tar -C "$ROOT" --exclude target --exclude '*.csv' -czf - client-part1 client-part2 |
            remote "$CLIENT_IP" 'tar -xzf -'
        remote "$CLIENT_IP" 'source /etc/profile.d/a1.sh; for p in client-part1 client-part2; do (cd $p && mvn -q -B compile) || exit 1; done' </dev/null
    fi
    print_run_commands
}

command_name="${1:-}"
case "$command_name" in
    start|stop|status|ips|deploy) ;;
    *) sed -n '2,11p' "${BASH_SOURCE[0]}"; exit 1 ;;
esac
check_tools
load_ids
case "$command_name" in
    start) cmd_start ;;
    stop) cmd_stop "${2:-}" ;;
    status) cmd_status ;;
    ips) open_ports; write_env; print_run_commands ;;
    deploy) cmd_deploy ;;
esac
