#!/bin/bash
set -Eeuo pipefail
umask 022
trap 'echo "NTI BOOT FAILED line $LINENO" > /var/lib/nti-failed' ERR
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a ANSIBLE_NOCOLOR=1
install -d -m 700 /opt/nti/ansible
cd /opt/nti/ansible
systemctl mask --runtime nginx.service
apt-get -o Acquire::Retries=3 -o DPkg::Lock::Timeout=120 update
apt-get -y -o Acquire::Retries=3 -o DPkg::Lock::Timeout=120 install nginx docker.io python3-boto3 ansible-core curl openssl nftables logrotate unattended-upgrades
if ! command -v docker >/dev/null; then apt-get install -y docker-cli; fi
systemctl enable --now docker
rm -f /etc/nginx/sites-enabled/default
cat >/etc/nginx/sites-available/nti-health <<'NG'
server {
 listen 80 default_server;
 server_name _;
 server_tokens off;
 location / {
  proxy_pass http://127.0.0.1:3001;
  proxy_set_header Host $host;
  proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
  proxy_set_header X-Forwarded-Proto $http_x_forwarded_proto;
 }
}
NG
ln -sfn /etc/nginx/sites-available/nti-health /etc/nginx/sites-enabled/nti-health
/usr/bin/python3 - <<'BOOT'
import boto3,base64,os,subprocess,tempfile
os.umask(0o077)
s=boto3.Session(region_name="eu-north-1")
if s.get_credentials().method!='iam-role': raise RuntimeError("Missing instance profile")
img="155980438968.dkr.ecr.eu-north-1.amazonaws.com/nti-flask-app@sha256:48ebde2277bdb724f22deff430f88356eca6b3ca72e76e06ed420260dd92d398"
import json
d=json.loads(s.client('secretsmanager').get_secret_value(SecretId='nti/dev/database')['SecretString'])
if d['dbname']!='appdb' or d['username']!='appuser': raise RuntimeError('DB identity changed')
env=dict(DB_HOST='10.20.4.36',DB_PORT=str(d['port']),DB_USER=d['username'],DB_NAME=d['dbname'],DB_PASSWORD=d['password'],PORT='3000')
token=s.client('ecr').get_authorization_token()['authorizationData'][0]['authorizationToken']
with tempfile.TemporaryDirectory(dir='/run') as tmp:
    os.environ['DOCKER_CONFIG']=tmp
    subprocess.run(['docker','login','--username','AWS','--password-stdin',img.split('/')[0]],input=base64.b64decode(token).split(b':',1)[1],check=True)
    subprocess.run(['docker','pull',img],check=True)
    args=['docker','run','-d','--name','nti-app','--label','nti.managed=true','--restart','unless-stopped','--security-opt','no-new-privileges=true','--log-driver','json-file','--log-opt','max-size=10m','--log-opt','max-file=3','-p','127.0.0.1:3001:3000']
    for key in env: args.extend(['-e',key])
    subprocess.run(args+[img],env={**os.environ,**env},check=True)
BOOT
for p in healthz db-check notes; do
 curl -fsS --retry 8 --retry-connrefused --retry-delay 3 --max-time 15 -o /dev/null "http://127.0.0.1:3001/$p"
done
nginx -t
systemctl unmask --runtime nginx.service
systemctl enable --now nginx
cat >nti-security-hardening.yml <<'NTI_EOF'
---
- name: NTI Server Security Hardening
  hosts: localhost
  connection: local
  become: true
  gather_facts: false

  vars:
    ansible_python_interpreter: "{{ ansible_playbook_python }}"

  tasks:

    - name: Install security packages
      block:
        - ansible.builtin.apt:
            name:
              - nftables
              - unattended-upgrades
              - logrotate
            state: present
            lock_timeout: 60
            policy_rc_d: 101

      rescue:
        - ansible.builtin.apt:
            name:
              - nftables
              - unattended-upgrades
              - logrotate
            state: present
            update_cache: true
            lock_timeout: 60
            policy_rc_d: 101

    - name: Ensure SSH runtime directory
      ansible.builtin.file:
        path: /run/sshd
        state: directory
        owner: root
        group: root
        mode: '0755'

    - name: Apply SSH security configuration
      block:

        - name: Create SSH hardening configuration
          ansible.builtin.copy:
            dest: /etc/ssh/sshd_config.d/00-nti-hardening.conf
            owner: root
            group: root
            mode: '0644'
            backup: true
            content: |
              PermitRootLogin no
              PasswordAuthentication no
              KbdInteractiveAuthentication no
              PubkeyAuthentication yes
              PermitEmptyPasswords no
          register: ssh_config

        - name: Validate SSH syntax
          ansible.builtin.command: /usr/sbin/sshd -t
          changed_when: false

        - name: Verify effective SSH configuration
          ansible.builtin.command: /usr/sbin/sshd -T
          register: ssh_effective
          changed_when: false

        - name: Verify SSH security settings
          ansible.builtin.assert:
            that:
              - "'permitrootlogin no' in ssh_effective.stdout_lines"
              - "'passwordauthentication no' in ssh_effective.stdout_lines"
              - "'kbdinteractiveauthentication no' in ssh_effective.stdout_lines"
              - "'pubkeyauthentication yes' in ssh_effective.stdout_lines"

        - name: Reload SSH service
          ansible.builtin.systemd:
            name: ssh
            state: reloaded
          when: ssh_config.changed

      rescue:

        - name: Restore previous SSH configuration
          ansible.builtin.copy:
            src: "{{ ssh_config.backup_file }}"
            dest: /etc/ssh/sshd_config.d/00-nti-hardening.conf
            remote_src: true
          when: ssh_config.backup_file is defined

        - name: Remove invalid new SSH configuration
          ansible.builtin.file:
            path: /etc/ssh/sshd_config.d/00-nti-hardening.conf
            state: absent
          when:
            - ssh_config.changed | default(false)
            - ssh_config.backup_file is not defined

        - ansible.builtin.fail:
            msg: SSH hardening validation failed. Configuration rolled back.

    - name: Configure automatic security updates
      ansible.builtin.copy:
        dest: /etc/apt/apt.conf.d/99nti-security-updates
        mode: '0644'
        content: |
          APT::Periodic::Update-Package-Lists "1";
          APT::Periodic::Unattended-Upgrade "1";
          Unattended-Upgrade::Automatic-Reboot "false";

    - name: Enable update and log rotation timers
      ansible.builtin.systemd:
        name: "{{ item }}"
        enabled: true
        state: started
      loop:
        - apt-daily.timer
        - apt-daily-upgrade.timer
        - logrotate.timer

    - name: Check NTP service
      ansible.builtin.command:
        cmd: timedatectl show --property=NTP --value
      register: ntp_status
      changed_when: false

    - name: Enable time synchronization
      ansible.builtin.command: timedatectl set-ntp true
      when: ntp_status.stdout != 'yes'

    - name: Verify time synchronization
      ansible.builtin.command: timedatectl status
      register: clock_status
      changed_when: false

    - name: Display time status
      ansible.builtin.debug:
        var: clock_status.stdout_lines

    - name: Create firewall configuration directory
      ansible.builtin.file:
        path: /etc/nti
        state: directory
        mode: '0755'

    - name: Create isolated NTI firewall rules
      ansible.builtin.copy:
        dest: /etc/nti/host-firewall.nft
        mode: '0600'
        content: |
          add table inet nti_host_filter
          delete table inet nti_host_filter

          table inet nti_host_filter {
              chain input {
                  type filter hook input priority -5; policy drop;

                  iifname "lo" accept
                  ct state established,related accept
                  ct state invalid drop

                  ip protocol icmp accept
                  meta l4proto ipv6-icmp accept

                  udp sport 67 udp dport 68 accept
                  udp sport 547 udp dport 546 accept

                  ip saddr { {{ allowed_cidrs | join(', ') }} } tcp dport { {{ allowed_ports | join(', ') }} } accept

                  counter drop
              }
          }

    - name: Validate firewall rules
      ansible.builtin.command:
        cmd: /usr/sbin/nft -c -f /etc/nti/host-firewall.nft
      changed_when: false

    - name: Install persistent firewall service
      ansible.builtin.copy:
        dest: /etc/systemd/system/nti-host-firewall.service
        mode: '0644'
        content: |
          [Unit]
          Description=NTI Host Firewall
          After=nftables.service
          Before=nginx.service postgresql.service

          [Service]
          Type=oneshot
          RemainAfterExit=yes
          ExecStart=/usr/sbin/nft -f /etc/nti/host-firewall.nft
          ExecReload=/usr/sbin/nft -f /etc/nti/host-firewall.nft
          ExecStop=-/usr/sbin/nft delete table inet nti_host_filter

          [Install]
          WantedBy=multi-user.target

    - name: Schedule emergency firewall rollback
      ansible.builtin.command:
        argv:
          - systemd-run
          - --collect
          - "--unit={{ rollback_unit }}"
          - --on-active=10min
          - /usr/sbin/nft
          - delete
          - table
          - inet
          - nti_host_filter

    - name: Activate isolated firewall
      ansible.builtin.command:
        cmd: /usr/sbin/nft -f /etc/nti/host-firewall.nft

    - name: Verify firewall rules
      ansible.builtin.command:
        cmd: /usr/sbin/nft list table inet nti_host_filter
      register: firewall_status
      changed_when: false

    - name: Display firewall
      ansible.builtin.debug:
        var: firewall_status.stdout_lines

    - name: Verify application
      ansible.builtin.uri:
        url: "http://127.0.0.1{{ item }}"
        status_code: 200
        use_proxy: false
        timeout: 15
      loop:
        - /healthz
        - /db-check
        - /notes
      when: nti_role == 'app'

    - name: Verify PostgreSQL
      ansible.builtin.command:
        cmd: pg_isready -h 127.0.0.1 -p 5432
      changed_when: false
      when: nti_role == 'db'

    - name: Verify database backup timer
      ansible.builtin.command:
        cmd: systemctl is-active nti-db-backup.timer
      changed_when: false
      when: nti_role == 'db'


NTI_EOF
cat >nti-nginx-tls.yml <<'NTI_EOF'
---
- name: NTI Nginx TLS Configuration
  hosts: localhost
  connection: local
  become: true
  gather_facts: false

  vars:
    ansible_python_interpreter: "{{ ansible_playbook_python }}"
    tls_dir: /etc/nginx/nti-ssl
    tls_site: /etc/nginx/conf.d/nti-https.conf

  tasks:

    - name: Verify existing Nginx configuration
      ansible.builtin.command: nginx -t
      changed_when: false

    - name: Verify Docker application before deployment
      ansible.builtin.uri:
        url: "http://127.0.0.1:3001{{ item }}"
        status_code: 200
        use_proxy: false
        timeout: 15
      loop:
        - /healthz
        - /db-check
        - /notes

    - name: Create secure certificate directory
      ansible.builtin.file:
        path: "{{ tls_dir }}"
        state: directory
        owner: root
        group: root
        mode: '0700'

    - name: Check existing certificate
      ansible.builtin.stat:
        path: "{{ tls_dir }}/nti.crt"
      register: existing_cert

    - name: Check existing private key
      ansible.builtin.stat:
        path: "{{ tls_dir }}/nti.key"
      register: existing_key

    - name: Prevent replacement of incomplete certificate pair
      ansible.builtin.assert:
        that:
          - existing_cert.stat.exists == existing_key.stat.exists
        fail_msg: Incomplete certificate pair detected.

    - name: Generate self signed certificate
      ansible.builtin.shell: |
        set -eu
        umask 077

        openssl req -x509 -nodes \
          -newkey rsa:2048 \
          -sha256 \
          -days 365 \
          -keyout /etc/nginx/nti-ssl/nti.key \
          -out /etc/nginx/nti-ssl/nti.crt \
          -subj "/C=EG/O=NTI DevOps/CN=localhost" \
          -addext "subjectAltName=DNS:localhost,IP:127.0.0.1"
      args:
        executable: /bin/bash
      when: not existing_cert.stat.exists

    - name: Protect TLS private key
      ansible.builtin.file:
        path: "{{ tls_dir }}/nti.key"
        owner: root
        group: root
        mode: '0600'

    - name: Verify certificate validity
      ansible.builtin.command:
        cmd: openssl x509 -checkend 86400 -noout -in /etc/nginx/nti-ssl/nti.crt
      changed_when: false

    - name: Inspect existing TLS site
      ansible.builtin.stat:
        path: "{{ tls_site }}"
      register: site_before

    - name: Configure and validate HTTPS
      block:

        - name: Deploy HTTPS reverse proxy
          ansible.builtin.copy:
            dest: "{{ tls_site }}"
            owner: root
            group: root
            mode: '0644'
            backup: true
            content: |
              server {
                  listen 443 ssl default_server;
                  server_name _;

                  server_tokens off;

                  ssl_certificate /etc/nginx/nti-ssl/nti.crt;
                  ssl_certificate_key /etc/nginx/nti-ssl/nti.key;

                  ssl_protocols TLSv1.2 TLSv1.3;
                  ssl_session_cache shared:NTISSL:10m;
                  ssl_session_timeout 10m;
                  ssl_session_tickets off;

                  add_header Strict-Transport-Security "max-age=86400" always;
                  add_header X-Content-Type-Options "nosniff" always;
                  add_header X-Frame-Options "SAMEORIGIN" always;
                  add_header Referrer-Policy "strict-origin-when-cross-origin" always;
                  add_header Permissions-Policy "camera=(), microphone=(), geolocation=()" always;

                  location / {
                      proxy_pass http://127.0.0.1:3001;
                      proxy_http_version 1.1;

                      proxy_set_header Host $host;
                      proxy_set_header X-Real-IP $remote_addr;
                      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
                      proxy_set_header X-Forwarded-Proto https;
                      proxy_set_header Connection "";

                      proxy_connect_timeout 10s;
                      proxy_read_timeout 60s;
                      proxy_send_timeout 60s;
                  }
              }
          register: tls_config

        - name: Validate complete Nginx configuration
          ansible.builtin.command: nginx -t
          changed_when: false

        - name: Reload Nginx
          ansible.builtin.systemd:
            name: nginx
            state: reloaded
          when: tls_config.changed

        - name: Wait for HTTPS listener
          ansible.builtin.wait_for:
            host: 127.0.0.1
            port: 443
            timeout: 20

        - name: Verify HTTPS endpoints
          ansible.builtin.uri:
            url: "https://127.0.0.1{{ item }}"
            ca_path: /etc/nginx/nti-ssl/nti.crt
            validate_certs: true
            status_code: 200
            use_proxy: false
            timeout: 15
            return_content: false
          loop:
            - /
            - /healthz
            - /db-check
            - /notes

        - name: Verify original HTTP endpoints
          ansible.builtin.uri:
            url: "http://127.0.0.1{{ item }}"
            status_code: 200
            use_proxy: false
            timeout: 15
          loop:
            - /healthz
            - /db-check
            - /notes

        - name: Verify TLS versions and security headers
          ansible.builtin.shell: |
            set -euo pipefail

            CERT=/etc/nginx/nti-ssl/nti.crt
            URL=https://127.0.0.1/healthz

            curl --noproxy '*' --cacert "$CERT" \
              --tlsv1.2 --tls-max 1.2 \
              --max-time 15 -fsS -o /dev/null "$URL"

            echo "TLS 1.2: SUCCESS"

            curl --noproxy '*' --cacert "$CERT" \
              --tlsv1.3 --tls-max 1.3 \
              --max-time 15 -fsS -o /dev/null "$URL"

            echo "TLS 1.3: SUCCESS"

            HEADERS=$(curl --noproxy '*' \
              --cacert "$CERT" \
              --max-time 15 -fsS -D - -o /dev/null "$URL")

            for HEADER in \
              Strict-Transport-Security \
              X-Content-Type-Options \
              X-Frame-Options \
              Referrer-Policy \
              Permissions-Policy
            do
              grep -i "^${HEADER}:" <<< "$HEADERS"
            done

            if grep -qi '^Server: nginx/' <<< "$HEADERS"; then
              echo "ERROR: Nginx version exposed"
              exit 1
            fi

            echo "SECURITY HEADERS: SUCCESS"

            openssl x509 -in "$CERT" \
              -noout -subject -dates -fingerprint -sha256

          args:
            executable: /bin/bash
          register: tls_results
          changed_when: false

        - name: Display TLS results
          ansible.builtin.debug:
            var: tls_results.stdout_lines

      rescue:

        - name: Restore existing TLS site
          ansible.builtin.copy:
            src: "{{ tls_config.backup_file }}"
            dest: "{{ tls_site }}"
            remote_src: true
          when:
            - tls_config.backup_file is defined

        - name: Remove failed new TLS site
          ansible.builtin.file:
            path: "{{ tls_site }}"
            state: absent
          when:
            - not site_before.stat.exists

        - name: Validate restored configuration
          ansible.builtin.command: nginx -t
          changed_when: false

        - name: Reload restored configuration
          ansible.builtin.systemd:
            name: nginx
            state: reloaded

        - ansible.builtin.fail:
            msg: TLS deployment failed. Previous Nginx site restored.


NTI_EOF
ansible-playbook -i localhost, -c local nti-security-hardening.yml -e '{"nti_role":"app","allowed_cidrs":["10.20.1.0/24","10.20.3.0/24"],"allowed_ports":[80,443],"rollback_unit":"nti-fw-firstboot"}'
systemctl daemon-reload
systemctl enable --now nti-host-firewall.service
systemctl stop nti-fw-firstboot.timer
nft list table inet nti_host_filter >/dev/null
ansible-playbook -i localhost, -c local nti-nginx-tls.yml
touch /var/lib/nti-ready
