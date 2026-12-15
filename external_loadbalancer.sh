#!/bin/bash

set -ex -o pipefail

source common.sh
source network.sh
source utils.sh


sudo firewall-cmd --zone=libvirt --add-port=6443/tcp
sudo firewall-cmd --zone=libvirt --add-port=8080/tcp
sudo firewall-cmd --zone=libvirt --add-port=22623/tcp

haproxy_config="${WORKING_DIR}/haproxy.cfg"
echo "$haproxy_config"


if [ "$IP_STACK" = "v6" ]
then
     master0=$(nth_ip "$EXTERNAL_SUBNET_V6" 20)
     master1=$(nth_ip "$EXTERNAL_SUBNET_V6" 21)
     master2=$(nth_ip "$EXTERNAL_SUBNET_V6" 22)
     worker0=$(nth_ip "$EXTERNAL_SUBNET_V6" 23)
     worker1=$(nth_ip "$EXTERNAL_SUBNET_V6" 24)
     bootstrap=$(nth_ip "$EXTERNAL_SUBNET_V6" 9)
else

     master0=$(nth_ip "$EXTERNAL_SUBNET_V4" 20)
     master1=$(nth_ip "$EXTERNAL_SUBNET_V4" 21)
     master2=$(nth_ip "$EXTERNAL_SUBNET_V4" 22)
     worker0=$(nth_ip "$EXTERNAL_SUBNET_V4" 23)
     worker1=$(nth_ip "$EXTERNAL_SUBNET_V4" 24)
     bootstrap=$(nth_ip "$EXTERNAL_SUBNET_V4" 9)
fi

cat << EOF > "$haproxy_config"
defaults
    mode                    tcp
    log                     global
    timeout connect         10s
    timeout client          1m
    timeout server          1m
frontend main
    bind :::6443 v4v6
    default_backend api
frontend ingress
    bind :::8080  v4v6
    default_backend ingress
frontend https
    bind :::443 v4v6
    default_backend https
frontend mcs
    bind :::22623 v4v6
    default_backend mcs
frontend ironic
    bind :::6385 v4v6
    default_backend ironic
backend api
    option  httpchk GET /readyz HTTP/1.0
    option  log-health-checks
    balance roundrobin
    server master-0 ${master0}:6443 check check-ssl inter 1s fall 2 rise 3 verify none
    server master-1 ${master1}:6443 check check-ssl inter 1s fall 2 rise 3 verify none
    server master-2 ${master2}:6443 check check-ssl inter 1s fall 2 rise 3 verify none
    server bootstrap ${bootstrap}:6443 check check-ssl inter 1s fall 2 rise 3 verify none
backend ingress
    option  httpchk GET /healthz/ready  HTTP/1.0
    option  log-health-checks
    balance roundrobin
    server master-0 ${master0}:80 check check-ssl port 1936 inter 1s fall 2 rise 3 verify none
    server master-1 ${master1}:80 check check-ssl port 1936 inter 1s fall 2 rise 3 verify none
    server master-2 ${master2}:80 check check-ssl port 1936 inter 1s fall 2 rise 3 verify none
    server w-0 ${worker0}:80 check check-ssl port 1936 inter 1s fall 2 rise 3 verify none
    server w-1 ${worker1}:80 check check-ssl port 1936 inter 1s fall 2 rise 3 verify none
backend https
    option  httpchk GET /healthz/ready  HTTP/1.0
    option  log-health-checks
    balance roundrobin
    server master-0 ${master0}:443 check check-ssl port 1936 inter 1s fall 2 rise 3 verify none
    server master-1 ${master1}:443 check check-ssl port 1936 inter 1s fall 2 rise 3 verify none
    server master-2 ${master2}:443 check check-ssl port 1936 inter 1s fall 2 rise 3 verify none
    server w-0 ${worker0}:443 check check-ssl port 1936 inter 1s fall 2 rise 3 verify none
    server w-1 ${worker1}:443 check check-ssl port 1936 inter 1s fall 2 rise 3 verify none
    server bootstrap ${bootstrap}:443 check check-ssl port 1936 inter 1s fall 2 rise 3 verify none
backend mcs
    option  httpchk GET /config/master  HTTP/1.0
    option  log-health-checks
    balance roundrobin
    server master-0 ${master0}:22623 check check-ssl inter 1s fall 2 rise 3 verify none
    server master-1 ${master1}:22623 check check-ssl inter 1s fall 2 rise 3 verify none
    server master-2 ${master2}:22623 check check-ssl inter 1s fall 2 rise 3 verify none
    server w-0 ${worker0}:22623 check check-ssl inter 1s fall 2 rise 3 verify none
    server w-1 ${worker1}:22623 check check-ssl inter 1s fall 2 rise 3 verify none
    server bootstrap ${bootstrap}:22623 check check-ssl inter 1s fall 2 rise 3 verify none
backend ironic
    option  httpchk GET /v1  HTTP/1.0
    option  log-health-checks
    balance roundrobin
    server master-0 ${master0}:6385 check check-ssl inter 30s fall 2 rise 3 verify none
    server master-1 ${master1}:6385 check check-ssl inter 30s fall 2 rise 3 verify none
    server master-2 ${master2}:6385 check check-ssl inter 30s fall 2 rise 3 verify none
    server w-0 ${worker0}:6385 check check-ssl inter 1s fall 2 rise 3 verify none
    server w-1 ${worker1}:6385 check check-ssl inter 1s fall 2 rise 3 verify none
    server bootstrap ${bootstrap}:6385 check check-ssl inter 30s fall 2 rise 3 verify none
EOF

# Remove any pre-existing container so a retry picks up the current image and mounts.
sudo podman rm -f "extlb-${CLUSTER_NAME}" || true
sudo podman run -d --pull=missing --net host --name "extlb-${CLUSTER_NAME}" -v "${WORKING_DIR}:/etc/haproxy:ro,z" --entrypoint /usr/sbin/haproxy "${EXTLB_HAPROXY_IMAGE}" -f /etc/haproxy/haproxy.cfg

sleep 5

if [ "$(curl  --fail  "https://$(wrap_if_ipv6 "${PROVISIONING_HOST_EXTERNAL_IP}"):6443/version" --insecure)" ]; then
    echo " API is available through LB"
else
    echo " Can't access API through  LB"
fi


if [ "$(curl  --fail  --header "Host: console-openshift-console.apps.ostest.test.metalkube.org" "http://$(wrap_if_ipv6 "${PROVISIONING_HOST_EXTERNAL_IP}"):8080"  -I -L --insecure)" ]; then
    echo " Ingress is available through LB"
else
    echo " Can't access Ingress through LB"
fi
