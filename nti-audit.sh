#!/usr/bin/env bash
# NTI project snapshot. Run as abdo on RedHat1. SSM inspection on known hosts. No ASG changes, deployment or termination.
set -eu
umask 077
export PATH="$HOME/.local/bin:$HOME/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
export AWS_REGION=eu-north-1 AWS_DEFAULT_REGION=eu-north-1 AWS_PAGER="" AWS_CLI_AUTO_PROMPT=off AWS_MAX_ATTEMPTS=2
exec python3 - <<'PY'
import os, re, sys, tempfile, subprocess, json, shutil, ssl, http.client, datetime
from pathlib import Path
from collections import Counter
from urllib.parse import urlsplit
os.environ.update(GIT_TERMINAL_PROMPT='0',GIT_SSH_COMMAND='ssh -o BatchMode=yes -o StrictHostKeyChecking=yes',AWS_PAGER='',ANSIBLE_NOCOLOR='1')
home=Path.home()
repo=home/'NTI-DevOps-GP'
out=home/'nti-result.txt'
if os.geteuid()==0:
    sys.exit("Run as abdo without sudo.")

backup=home/'nti-backups'
if backup.is_symlink() or out.is_symlink():
    sys.exit('Refusing a symlink at the report or backup path.')
backup.mkdir(mode=0o700,exist_ok=True)
stamp=datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%S%fZ')
prior=''
if out.exists():
    old=backup/('result-'+stamp+'.txt')
    with old.open('xb') as dst, out.open('rb') as src:
        shutil.copyfileobj(src,dst)
    prior=old.read_text(errors='replace')[-100000:]
    print('Previous report preserved:',old)
log=tempfile.NamedTemporaryFile('w',dir=home,delete=False,encoding='utf-8')
counts=Counter()
def say(msg):
    print(msg,flush=True)
    print(msg,file=log,flush=True)
def mark(status,item,info=''):
    counts[status]+=1
    say('[%s] %s %s'%(status,item,info))
def check(condition,item,info=''):
    mark('PASS' if condition else 'REVIEW',item,info)
def cmd(*args):
    try:
        p=subprocess.run(args,text=True,capture_output=True,timeout=90 if args[0] in ("ansible-lint","gitleaks") else 35)
        return p.returncode,p.stdout,p.stderr
    except (OSError,subprocess.TimeoutExpired) as e:
        return 127,'',type(e).__name__
def local():
    say('=== LOCAL EVIDENCE ===')
    for s in ['NTI ASG + HTTPS V2','HTTPS 100% | HTTP 0%','CANARY TERMINATED','ATTEMPTING ROLLBACK','Already routed to HTTPS','DOCKER MIGRATION: SUCCESS','SECURITY HARDENING: SUCCESS','Traceback','BOOTSTRAP_OK']:
        if s in prior: say('Prior report marker (historical only): '+s)
    rc,rev,_=cmd('git','rev-parse','--short','HEAD')
    if not rc: say('Local HEAD '+rev.strip())
    rc,files,_=cmd('git','ls-files')
    if not rc:
        paths=files.splitlines()
        risky=[p for p in paths if (Path(p).name=='.env' or Path(p).name.startswith('.env.') or p.endswith('.key')) and Path(p).name!='.env.example']
        check(not risky,'Tracked .env/key filename check only','count='+str(len(risky)))
        for f in ['README.md','DEPLOYMENT_GUIDE.md','ansible/playbooks/nti-security-hardening.yml','ansible/playbooks/nti-nginx-tls.yml','ansible/playbooks/nti-docker-migration.yml']:
            mark('PASS' if f in paths and Path(f).is_file() else 'REVIEW',f,'tracked' if f in paths else ('local only' if Path(f).is_file() else 'missing'))
        say('Local Ansible role directories: '+str(len(list(Path('ansible/roles').glob('*/tasks')))))
    rc,tags,_=cmd('git','tag','--list','task-*')
    if not rc:
        for t in ('task-1','task-2','task-3'): check(t in tags.splitlines(),'Local tag '+t)
    rc,status,_=cmd('git','status','--porcelain')
    if not rc: say('Working tree status entries: '+str(len(status.splitlines())))
profile=os.getenv('NTI_PROFILE','terraform-login')
region='eu-north-1'
def aws(service,op,*args):
    rc,s,e=cmd('aws','--profile',profile,'--region',region,'--output','json','--no-cli-pager',service,op,*args)
    if rc:
        match=re.search(r'error occurred \(([A-Za-z0-9.:-]+)\)',e)
        msg=match.group(1) if match else 'CLI unavailable, timeout or authentication issue'
        if 'expired' in e.lower() or 'aws login' in e.lower(): msg='Session expired. Sign in to terraform-login before rerunning.'
        if 'profile' in e and 'could not be found' in e: msg='Profile not found'
        mark('UNKNOWN',service+' '+op,msg)
        return None
    return json.loads(s)
def probe(host):
    say('=== PUBLIC ALB GET ONLY ===')
    ctx=ssl.create_default_context()
    for path in ['/healthz','/db-check','/notes','/']:
        try:
            if path=='/':
                c=http.client.HTTPConnection(host,timeout=10)
            else:
                c=http.client.HTTPSConnection(host,timeout=10,context=ctx)
            try:
                c.request('GET',path)
                r=c.getresponse()
            except ssl.SSLCertVerificationError:
                c.close()
                mark('REVIEW','Public certificate','untrusted or hostname mismatch. Following GETs are unauthenticated diagnostics only.')
                ctx=ssl._create_unverified_context()
                c=http.client.HTTPSConnection(host,timeout=10,context=ctx)
                c.request('GET',path)
                r=c.getresponse()
            if path=='/':
                u=urlsplit(r.getheader('Location',''))
                check(r.status in (301,302,307,308) and u.scheme=='https' and u.hostname==host,'HTTP redirect to same host HTTPS',str(r.status))
                continue
            body=r.read(1048577)
            if path=='/healthz':
                if ctx.verify_mode==ssl.CERT_REQUIRED: mark('PASS','Public certificate trust and hostname')
                check(bool(re.search(r'max-age\s*=\s*[1-9]',r.getheader('Strict-Transport-Security',''),re.I)),'HSTS on /healthz')
                say('Other headers present: '+', '.join(h for h in ('X-Content-Type-Options','X-Frame-Options','Content-Security-Policy','Referrer-Policy') if r.getheader(h)))
                valid=body.strip().lower()==b'ok'
            elif path=='/db-check': valid=body.startswith(b'DB connection successful')
            else: valid='application/json' in r.getheader('Content-Type','') and isinstance(json.loads(body),list)
            check(r.status==200 and valid,'HTTPS GET '+path+' status and body',str(r.status))
        except Exception as exc:
            mark('UNKNOWN','GET '+path,type(exc).__name__)
        finally:
            if 'c' in locals(): c.close()
import time, gzip, base64
def evidence():
    say('=== TASK 1 / REPO AND SUBMISSION ===')
    for i in ['Local Docker build, 200/500/200 DB recovery and notes persistence','GitHub Actions green run','Two-host Docker migration and firewall hardening on Dec 17']:
        mark('HISTORY',i)
    if 'NTI BOOT FAILED line 48' in prior:
        mark('HISTORY','Canary failed during app probes on 3001. Endpoint unknown.')
    for name,argv in [
        ('Local Compose validation',['docker','compose','config','--quiet']),
        ('Ansible lint offline',['ansible-lint','--offline','ansible/']),
        ('Terraform formatting (bonus)',['terraform','fmt','-check','-recursive','terraform'])]:
        if not shutil.which(argv[0]) or (argv[0]=='terraform' and not Path('terraform').is_dir()):
            mark('UNKNOWN',name,'tool or directory missing')
            continue
        rc,s,e=cmd(*argv)
        mark('PASS' if rc==0 else 'UNKNOWN' if rc==127 else 'REVIEW',name,'exit='+str(rc))
        if rc and argv[0]=='ansible-lint':
            for rule in sorted(set(re.findall(r'(?m)^([a-z][a-z0-9-]+(?:\[[a-z_-]+\])?):',s+e)))[:15]:
                say('lint rule: '+rule)
    rc,files,_=cmd('git','ls-files')
    if not rc:
        for label,pat in [('Architecture artifact',r'(?i)(architec|diagram|\.drawio)'),('Evidence images',r'(?i)\.(png|jpg|webp|jpeg)$'),('CI workflow',r'^\.github/workflows/.+ya?ml$|Jenkinsfile'),('Ansible roles',r'^ansible/roles/[^/]+/tasks/main\.ya?ml$'),('Templates',r'\.j2$'),('Group variables',r'group_vars/'),('Terraform bonus',r'\.tf$')]:
            n=sum(bool(re.search(pat,f)) for f in files.splitlines())
            check(n>0,label+' tracked files (presence only)',str(n))
    def read(p):
        return p.read_text(errors='ignore') if p.is_file() and not p.is_symlink() else ''
    doc=read(Path('README.md'))+'\n'+read(Path('DEPLOYMENT_GUIDE.md'))
    for word in ['design decisions','restore','teardown|tear down|cleanup','healthz','db-check','zero.downtime','ansible','backup','security group','cost|budget','https']:
        check(bool(re.search(word,doc,re.I)),'Documentation keyword: '+word)
    docker=read(Path('Dockerfile'))
    check('gunicorn' in docker and '3000' in docker,'Dockerfile contains gunicorn and 3000')
    checks='\n'.join(read(p) for p in Path('ansible').rglob('*.y*ml') if '.venv' not in p.parts)
    for label,pat in [('DB provisioning','postgresql_db|createdb|create database'),('DB user','postgresql_user|createuser|create role'),('DB privileges','postgresql_privs|grant |revoke '),('Secret redaction','no_log: *true'),('Partial runs','tags:'),('Change handlers','notify:'),('Remote backup','pg_dump|backup'),('TLS','ssl_certificate'),('Log rotation','logrotate|max-size')]:
        check(bool(re.search(pat,checks,re.I)),'Ansible source hint only: '+label)
    if shutil.which('gitleaks'):
        rc,_,_=cmd('gitleaks','git','--redact','--no-banner','.')
        mark('PASS' if rc==0 else 'REVIEW' if rc==1 else 'UNKNOWN','Gitleaks local history, no findings printed','exit='+str(rc))
    else: mark('UNKNOWN','Gitleaks unavailable. Filename check cannot exclude leaked secrets.')
    rc,s,_=cmd('git','ls-remote','--tags','--refs','origin','refs/tags/task-*')
    if not rc:
        for t in ['task-1','task-2','task-3']:check('refs/tags/'+t in s.split(),'Remote tag '+t)
    else:mark('UNKNOWN','Remote tags inaccessible')
COMMON=r"""
export LC_ALL=C
testit(){ label=$1; shift; if "$@" >/dev/null 2>&1; then echo "PASS $label"; else echo "REVIEW $label"; fi; }
testit NTP_synced sh -c 'test "$(timedatectl show -p NTPSynchronized --value)" = yes'
testit Firewall_default_drop sh -c 'nft list table inet nti_host_filter | grep -q "policy drop"'
testit SSH_root_disabled sh -c '/usr/sbin/sshd -T | grep -qx "permitrootlogin no"'
testit SSH_password_disabled sh -c '/usr/sbin/sshd -T | grep -qx "passwordauthentication no"'
testit SSH_interactive_disabled sh -c '/usr/sbin/sshd -T | grep -qx "kbdinteractiveauthentication no"'
testit Auto_update_timer systemctl is-active --quiet apt-daily-upgrade.timer
testit Logrotate_timer systemctl is-active --quiet logrotate.timer
testit System_log_policy sh -c 'systemd-analyze cat-config systemd/journald.conf | grep -Eq "^(MaxRetentionSec|SystemMaxUse)=" || grep -Eq "rotate [0-9]+" /etc/logrotate.d/rsyslog'
"""
APP=r"""
testit NGINX_running systemctl is-active --quiet nginx
testit Docker_running systemctl is-active --quiet docker
testit Docker_app_running sh -c 'docker inspect --format "{{.State.Running}}" nti-app | grep -qx true'
testit Docker_ECR_image sh -c 'docker inspect --format "{{.Config.Image}}" nti-app | grep -Fq ".dkr.ecr.eu-north-1.amazonaws.com/nti-flask-app"'
testit Docker_restart_policy sh -c 'docker inspect --format "{{.HostConfig.RestartPolicy.Name}}" nti-app | grep -Eq "^(unless-stopped|always)$"'
testit Docker_rotation sh -c 'docker inspect --format "{{json .HostConfig.LogConfig.Config}}" nti-app | grep -q max-size'
testit Docker_loopback_3001 sh -c 'docker port nti-app 3000/tcp | grep -qx "127.0.0.1:3001"'
testit Docker_env_permissions sh -c 'find /opt/nti /etc/nti -type f -name "*.env*" ! -perm /077 -print -quit 2>/dev/null | grep -q .'
testit NGINX_log_policy grep -Eq 'rotate [0-9]+' /etc/logrotate.d/nginx
testit NGINX_valid nginx -t
cfg=$(nginx -T 2>/dev/null)
for directive in proxy_pass proxy_read_timeout proxy_connect_timeout client_max_body_size ssl_ciphers Strict-Transport-Security X-Forwarded-Proto X-Forwarded-For Host; do
  printf '%s\n' "$cfg" | grep -v '^[[:space:]]*#' | testit "Config_$directive" grep -Fq "$directive"
done
testit TLS_modern_protocol_directive sh -c 'nginx -T 2>/dev/null | grep -Eq "^[[:space:]]*ssl_protocols[[:space:]]+TLSv1.2[[:space:]]+TLSv1.3;"'
cert=/etc/nginx/nti-ssl/nti.crt
testit TLS_certificate_not_expired openssl x509 -in "$cert" -noout -checkend 0
key=$(printf '%s\n' "$cfg" | awk '$1=="ssl_certificate_key"{gsub(/;/,"",$2);print $2;exit}')
if [ ! -f "$key" ] || [ -n "$(find -L "$key" -perm /077 2>/dev/null)" ]; then echo "REVIEW TLS_key_mode"; else echo "PASS TLS_key_mode"; fi
for path in healthz db-check notes; do
 code=$(curl -q --max-time 10 --cacert "$cert" -so /dev/null -w '%{http_code}' "https://127.0.0.1/$path")
 testit "TLS_${path}_200" test "$code" = 200
done
code=$(curl -q --max-time 5 -so /dev/null -w '%{http_code}' http://127.0.0.1/)
case "$code" in 301|302|307|308) echo "PASS HTTP_root_redirect_status";; *) echo "REVIEW HTTP_root_redirect_status";; esac
testit Bootstrap_marker test -f /var/lib/nti-ready
"""
DB=r"""
testit PG_active systemctl is-active --quiet postgresql@16-main
testit Data_mount mountpoint -q /var/lib/postgresql
testit Persistent_mount sh -c 'findmnt --fstab --mountpoint /var/lib/postgresql'
testit Backup_timer_active sh -c 'systemctl list-timers --no-pager | grep -Ei "(nti|pg|postgres).*backup.*timer"'
testit PG_data_on_mount sh -c 'test "$(runuser -u postgres -- psql -XAtc "show data_directory")" = /var/lib/postgresql/16/main'
sql(){ runuser -u postgres -- psql -XAt -d appdb -v ON_ERROR_STOP=1 -c "$1" 2>/dev/null | grep -qx t; }
testit PG_notes_table sql "SELECT to_regclass('public.notes') IS NOT NULL"
testit PG_no_elevated_role sql "SELECT NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls) FROM pg_roles WHERE rolname='appuser'"
testit PG_app_not_database_owner sql "SELECT datdba <> 'appuser'::regrole FROM pg_database WHERE datname='appdb'"
testit PG_no_wide_HBA_app_rule sql "SELECT NOT EXISTS (SELECT 1 FROM pg_hba_file_rules WHERE ('appdb'=ANY(database) OR 'all'=ANY(database)) AND ('appuser'=ANY(user_name) OR 'all'=ANY(user_name)) AND (address IN ('all','0.0.0.0','::','10.0.0.0') OR auth_method='trust') AND type LIKE 'host%')"
testit PG_HBA_parses sql "SELECT NOT EXISTS (SELECT 1 FROM pg_hba_file_rules WHERE error IS NOT NULL)"
"""
def remote(iid,role):
    say('=== SSM '+role+' '+iid+' ===')
    script=COMMON+(APP if role=='app' else DB)+'\necho NTI_DONE'
    reply=aws('ssm','send-command','--instance-ids',iid,'--document-name','AWS-RunShellScript','--parameters',json.dumps({'commands':[script],'executionTimeout':['120']}),'--timeout-seconds','150','--comment','NTI read-only service checks')
    if not reply:return
    for _ in range(23):
        time.sleep(4)
        rc,s,e=cmd('aws','--profile',profile,'--region',region,'--output','json','--no-cli-pager','ssm','get-command-invocation','--command-id',reply['Command']['CommandId'],'--instance-id',iid)
        if rc and 'InvocationDoesNotExist' in e:continue
        if rc:break
        r=json.loads(s)
        if r['Status'] in ('Pending','InProgress','Delayed'):continue
        lines=r.get('StandardOutputContent','').splitlines()
        for line in lines:
            if re.fullmatch(r'(PASS|REVIEW) [A-Za-z0-9_-]+',line):mark(*line.split())
        if r['Status']=='Success' and 'NTI_DONE' in lines:return
        break
    mark('UNKNOWN','SSM incomplete for '+iid)
def network(g,ids,db,instances):
    vpc='vpc-069d579fa2570c828'
    appsg='sg-002cfdf66b055cd7d'
    dbsg='sg-0a23484059ec89aa1'
    albsg='sg-0788f67d90bde4701'
    say('=== TASK 2 / NETWORK AND AUTOMATION ===')
    if g:
        check(g.get('HealthCheckType')=='ELB','ASG uses ELB health')
        lt=g.get('LaunchTemplate',{})
        if lt.get('LaunchTemplateId')=='lt-0d0fa163e88debd89':
            versions=aws('ec2','describe-launch-template-versions','--launch-template-id',lt['LaunchTemplateId'],'--versions',lt['Version'])
            if versions:
                ver=versions['LaunchTemplateVersions'][0]
                say('Resolved template version '+str(ver['VersionNumber']))
                try:
                    data=base64.b64decode(ver['LaunchTemplateData'].get('UserData',''))
                    if data.startswith(b'\x1f\x8b'):data=gzip.decompress(data)
                    for token in ('ansible','docker','ecr','nti-ready','nginx','secretsmanager'):
                        check(token.encode() in data.lower(),'Active bootstrap text mentions '+token)
                except Exception:mark('UNKNOWN','User data parsing')
    sgs=aws('ec2','describe-security-groups','--group-ids',appsg,dbsg,albsg)
    if sgs:
        for sg in sgs['SecurityGroups']:
            name=sg['GroupId']
            rules=sg['IpPermissions']
            if name!=albsg:
                source,ports=(appsg,{5432}) if name==dbsg else (albsg,{80,443})
                good=bool(rules) and all(r.get('IpProtocol')=='tcp' and r.get('FromPort')==r.get('ToPort') and r.get('FromPort') in ports and not any(r.get(x) for x in ('IpRanges','Ipv6Ranges','PrefixListIds')) and {pair['GroupId'] for pair in r.get('UserIdGroupPairs',[])}=={source} for r in rules)
                check(good,name+' only expected SG and inbound ports')
            wide=any(r['IpProtocol']=='-1' and any(x.get('CidrIp')=='0.0.0.0/0' for x in r.get('IpRanges',[])) for r in sg['IpPermissionsEgress'])
            if wide:mark('REVIEW',name+' unrestricted IPv4 egress')
    tables=aws('ec2','describe-route-tables','--filters','Name=vpc-id,Values='+vpc)
    if not instances:return
    for res in instances['Reservations']:
        for i in res['Instances']:
            iid=i['InstanceId']
            role='db' if iid==db else 'app'
            if i.get('VpcId')!=vpc or i.get('State',{}).get('Name')!='running' or not ((iid==db and i.get('PrivateIpAddress')=='10.20.4.36') or (iid in ids and iid!=db and len(ids)<=4)):
                mark('UNKNOWN','Skipped unexpected instance '+iid)
                continue
            if role=='app':check({s['GroupId'] for s in i['SecurityGroups']}=={appsg},iid+' app SG only')
            check(i.get('MetadataOptions',{}).get('HttpTokens')=='required',iid+' IMDSv2')
            check(not any(n.get('Ipv6Addresses') for n in i['NetworkInterfaces']),iid+' no assigned IPv6')
            if tables:
                mapping={a.get('SubnetId','main'):t for t in tables['RouteTables'] for a in t['Associations'] if a.get('Main') or a.get('SubnetId')}
                rt=mapping.get(i['SubnetId'],mapping.get('main'))
                if rt:check(not any(r.get('GatewayId','').startswith('igw-') for r in rt['Routes']),iid+' no IGW route')
                else:mark('UNKNOWN','Route table '+iid)
            if os.getenv('NTI_SKIP_SSM')!='1': remote(iid,role)
            else: mark('UNKNOWN','SSM skipped by option')
def gaps():
    say('=== REMAINING PROOF / do not infer success from configuration ===')
    for x in ['Task 1: full history and image secret review if no prior evidence','Task 2: budget, least-privilege IAM and guide vs inventory','Task 2/3: replacement actually bootstraps with certificate, still serves traffic','Task 3: controlled release with concurrent HTTPS requests and zero failures','Task 3: authorized HTTPS write + read back, offsite restore to isolated DB, restart persistence','Task 3: Ansible second apply unchanged, check/diff, roles and handler review','Task 3: TLS cipher scan, negative DB and SSH access tests, retention and secret handling','Submission: screenshots, diagram, design decisions, guide, tags, approved cleanup evidence']:
        mark('EVIDENCE_NEEDED',x)

def cloud():
    say('=== AWS Stockholm / profile '+profile+' ===')
    if not shutil.which('aws'):
        mark('UNKNOWN','AWS CLI missing')
        return
    rc,_,err=cmd('aws','--profile',profile,'--region',region,'--no-cli-pager','sts','get-caller-identity')
    if rc and ('expired' in err.lower() or 'aws login' in err.lower()) and profile=='terraform-login':
        print('Session expired. Type LOGIN to renew terraform-login in your browser, Enter to skip.')
        try:
            with open('/dev/tty','r') as tty, open('/dev/tty','w') as display:
                if tty.readline().strip()=='LOGIN':
                    subprocess.run(['aws','login','--profile',profile,'--region',region],stdin=tty,stdout=display,stderr=display,timeout=300)
        except (OSError,subprocess.TimeoutExpired): pass
    ident=aws('sts','get-caller-identity')
    if not ident or ident.get('Account')!='155980438968':
        mark('UNKNOWN','Cloud checks skipped','Expected project account not verified')
        return
    mark('PASS','Expected project account')
    result=aws('autoscaling','describe-auto-scaling-groups','--auto-scaling-group-names','nti-app-asg')
    g=((result or {}).get('AutoScalingGroups') or [{}])[0]
    members=g.get('Instances',[])
    ids={i['InstanceId'] for i in members}
    if result is not None:
        check(len(ids)>=2 and len(ids)==g.get('DesiredCapacity') and all(i['LifecycleState']=='InService' and i['HealthStatus']=='Healthy' for i in members),'ASG healthy at desired capacity',str(len(ids)))
        check(len({i['AvailabilityZone'] for i in members})>=2,'ASG spans two AZs')
        say('ASG template version: '+str(g.get('LaunchTemplate',{}).get('Version')))
        for i in members: say('Instance '+i['InstanceId']+' '+i['AvailabilityZone']+' LT '+str(i.get('LaunchTemplate',{}).get('Version')))
    lbdata=aws('elbv2','describe-load-balancers','--names','nti-alb')
    lb=((lbdata or {}).get('LoadBalancers') or [{}])[0]
    dns=lb.get('DNSName','')
    if lb.get('VpcId')=='vpc-069d579fa2570c828' and re.fullmatch(r'nti-alb-[0-9]+\.eu-north-1\.elb\.amazonaws\.com',dns,re.I):
        arn=lb['LoadBalancerArn']
        tls=set()
        resp=aws('elbv2','describe-target-groups','--load-balancer-arn',arn)
        for tg in (resp or {}).get('TargetGroups',[]):
            name=tg['TargetGroupName']
            ta=tg['TargetGroupArn']
            port=tg['Port']
            say('%s %s:%s health=%s %s'%(name,tg['Protocol'],port,tg.get('HealthCheckProtocol'),tg.get('HealthCheckPath')))
            if tg['Protocol']=='HTTPS' and port==443: tls.add(ta)
            h=aws('elbv2','describe-target-health','--target-group-arn',ta)
            if h is not None:
                entries=h['TargetHealthDescriptions']
                ready={x['Target']['Id'] for x in entries if x['TargetHealth']['State']=='healthy' and x['Target'].get('Port')==port}
                say(name+' healthy/registered: %s/%s'%(len(ready),len(entries)))
                if ids: check(ready==ids and len(entries)==len(ids),name+' matches healthy ASG targets')
        ls=aws('elbv2','describe-listeners','--load-balancer-arn',arn)
        if ls is not None and resp is not None:
            weights={}
            for listener in ls['Listeners']:
                if listener['Port']==443 and listener['Protocol']=='HTTPS':
                    for action in listener['DefaultActions']:
                        if action['Type']!='forward': continue
                        targets=action.get('ForwardConfig',{}).get('TargetGroups') or [action]
                        for t in targets:
                            key=t.get('TargetGroupArn','')
                            weights[key]=t.get('Weight',1)
                            say('Default route '+key.split('/')[-2]+' weight='+str(weights[key]))
            active={key for key,val in weights.items() if val>0}
            check(bool(active) and active<=tls,'443 default action routes exclusively to HTTPS targets')
            if g: check(bool(tls.intersection(g.get('TargetGroupARNs',[]))),'ASG attached to HTTPS target group')
        probe(dns)
    else: mark('UNKNOWN','ALB probes skipped','Expected ALB/VPC not verified')
    db='i-03bb07e3ac70e5d95'
    instances=aws('ec2','describe-instances','--instance-ids',*sorted(ids|{db}))
    if instances:
        for group in instances['Reservations']:
            for i in group['Instances']:
                check(not i.get('PublicIpAddress') and not any(n.get('Association',{}).get('PublicIp') for n in i['NetworkInterfaces']),i['InstanceId']+' no public IPv4')
                if i['InstanceId']==db:
                    check(i['State']['Name']=='running' and i['PrivateIpAddress']=='10.20.4.36','DB running at expected IP')
                    check({sg['GroupId'] for sg in i['SecurityGroups']}=={'sg-0a23484059ec89aa1'},'DB expected security group only')
                    vols=[m['Ebs'] for m in i['BlockDeviceMappings'] if m['DeviceName']!=i['RootDeviceName'] and 'Ebs' in m]
                    check(bool(vols) and all(not v['DeleteOnTermination'] for v in vols),'Non-root EBS retained on termination')
                    if vols:
                        v=aws('ec2','describe-volumes','--volume-ids',*[m['VolumeId'] for m in vols])
                        if v: check(bool(v['Volumes']) and all(d['Encrypted'] for d in v['Volumes']),'Non-root EBS encrypted')
    try:network(g,ids,db,instances)
    except Exception as ex:mark('UNKNOWN','Network or SSM',type(ex).__name__)
    images=aws('ecr','list-images','--repository-name','nti-flask-app','--max-items','1')
    if images is not None: check(bool(images.get('imageIds')),'ECR nti-flask-app contains image')
    secret=aws('secretsmanager','describe-secret','--secret-id','nti/dev/database')
    if secret: check(not secret.get('DeletedDate'),'DB secret metadata exists (value not read)')
    buckets=aws('s3api','list-buckets','--query','Buckets[].Name')
    if buckets is not None:
        names=[b for b in buckets if 'nti' in b.lower() and any(k in b.lower() for k in ['backup','postgres','pgdump'])]
        if not names: mark('UNKNOWN','No backup bucket identified by NTI naming pattern')
        for b in names[:3]:
            listing=aws('s3api','list-objects-v2','--bucket',b,'--max-keys','1000','--no-paginate')
            if listing is not None:
                dumps=[obj['LastModified'] for obj in listing.get('Contents',[]) if obj['Size'] and re.search(r'\.(dump|sql|backup|pgdump|tar)(\.(gz|gpg|enc|zst))?$',obj['Key'],re.I)]
                say('Possible backup objects in first page: '+str(len(dumps))+' latest seen: '+max(dumps,default='unknown'))
try:
    say('NTI status report '+stamp+' / inspection via AWS CLI + SSM')
    for fn in (local,evidence,cloud,gaps):
        try:
            if fn in (local,evidence):
                if not (repo/'.git').exists():
                    mark('UNKNOWN','Missing ~/NTI-DevOps-GP')
                    continue
                os.chdir(repo)
            fn()
        except Exception as exc: mark('UNKNOWN',fn.__name__,type(exc).__name__)
    say('NOT RUN: POST, restore, reboot, termination, failover, deployment, Ansible rerun, TLS cipher scan.')
    say('Summary: '+str(dict(counts)))
    say('END OF REPORT')
finally:
    log.close()
    os.replace(log.name,out)
    print('Report:',out)

PY
