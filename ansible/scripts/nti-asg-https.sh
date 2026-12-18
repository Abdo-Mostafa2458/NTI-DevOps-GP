#!/usr/bin/env bash
# Run with bash as abdo on RedHat1. Do not source.
set -euo pipefail
umask 077
export PATH="$HOME/.local/bin:$HOME/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
cd "$HOME/NTI-DevOps-GP"
mkdir -p ansible/scripts "$HOME/nti-backups"
if ! test "$0" -ef ansible/scripts/nti-asg-https.sh; then
  install -m 700 "$0" ansible/scripts/nti-asg-https.sh
fi
export AWS_DEFAULT_REGION=eu-north-1 AWS_REGION=eu-north-1 AWS_PAGER=""
unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_ACCESS_KEY_ID
/usr/bin/python3 -u - "$@" <<'PY' 2>&1 | /usr/bin/tee /home/abdo/nti-result.txt
import base64, gzip, json, pathlib, subprocess, time, sys, os, uuid, signal, re
import boto3
from botocore.config import Config
from botocore.exceptions import ClientError
P=pathlib.Path
A='nti-app-asg'
T='lt-0d0fa163e88debd89'
R='eu-north-1'
ACCOUNT='155980438968'
EXPECTED={'i-0a1a599f342e4ba23','i-0b11e00bcadd57a75'}
IMAGE=ACCOUNT+'.dkr.ecr.'+R+'.amazonaws.com/nti-flask-app@sha256:48ebde2277bdb724f22deff430f88356eca6b3ca72e76e06ed420260dd92d398'
def require(ok, why):
    if not ok: raise RuntimeError(why)
def encode(data): return base64.b64encode(data).decode()
def payload():
    prefix='''#!/bin/bash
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
img="__IMAGE__"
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
'''
    for name in ['nti-security-hardening.yml','nti-nginx-tls.yml']:
        data=(P('ansible/playbooks')/name).read_text()
        require(not re.search(r'(?im)^\s*(aws_secret_access_key|password|db_password|secret_key)\s*:|-----BEGIN .*PRIVATE KEY',data),'Sensitive content in playbook')
        require('NTI_EOF' not in data and 'connection: local' in data,'Unexpected playbook '+name)
        prefix+="cat >"+name+" <<'NTI_EOF'\n"+data+"\nNTI_EOF\n"
    script=prefix.replace('__IMAGE__',IMAGE)+'''ansible-playbook -i localhost, -c local nti-security-hardening.yml -e '{"nti_role":"app","allowed_cidrs":["10.20.1.0/24","10.20.3.0/24"],"allowed_ports":[80,443],"rollback_unit":"nti-fw-firstboot"}'
systemctl daemon-reload
systemctl enable --now nti-host-firewall.service
systemctl stop nti-fw-firstboot.timer
nft list table inet nti_host_filter >/dev/null
ansible-playbook -i localhost, -c local nti-nginx-tls.yml
touch /var/lib/nti-ready
'''
    subprocess.run(['bash','-n'],input=script.encode(),check=True)
    raw=gzip.compress(script.encode(),mtime=0)
    require(len(raw)<=16384,'User data too large')
    print('Bootstrap bytes:',len(raw))
    return encode(raw)

def init():
    global ec,elb,asg,ssm
    cred=json.loads(subprocess.check_output(['aws','configure','export-credentials','--profile','terraform-login','--format','process'],timeout=90))
    s=boto3.Session(aws_access_key_id=cred['AccessKeyId'],aws_secret_access_key=cred['SecretAccessKey'],aws_session_token=cred['SessionToken'],region_name=R)
    def client(name):
        return s.client(name,config=Config(connect_timeout=8,read_timeout=20,retries={'max_attempts':2}))
    require(client('sts').get_caller_identity()['Account']==ACCOUNT,'Wrong account')
    ec,elb,asg,ssm=map(client,['ec2','elbv2','autoscaling','ssm'])
def group():
    return asg.describe_auto_scaling_groups(AutoScalingGroupNames=[A])['AutoScalingGroups'][0]
def stable(g):
    return g['DesiredCapacity']==2 and {i['InstanceId'] for i in g['Instances']}==EXPECTED and all(i['LifecycleState']=='InService' and i['HealthStatus']=='Healthy' for i in g['Instances'])
def health(arn,port):
    rows=elb.describe_target_health(TargetGroupArn=arn)['TargetHealthDescriptions']
    h={(i['Target']['Id'],i['Target']['Port']):i['TargetHealth']['State'] for i in rows}
    print(port,h)
    return h=={(i,port):'healthy' for i in EXPECTED}
def wait(test,seconds,label):
    end=time.monotonic()+seconds
    while not test():
        if time.monotonic()>end: raise RuntimeError(label+' timed out')
        time.sleep(12)
def ready(instance):
    info=ssm.describe_instance_information(Filters=[dict(Key='InstanceIds',Values=[instance])])['InstanceInformationList']
    if not info or info[0]['PingStatus']!='Online': return False
    script=r"""set -eu
for i in $(seq 1 120); do
 if test -f /var/lib/nti-failed; then
   cat /var/lib/nti-failed
   grep -E '^(TASK |PLAY RECAP|localhost +:|E: |nginx: \[emerg\])' /var/log/cloud-init-output.log | tail -12
   exit 1
 fi
 if test -f /var/lib/nti-ready; then
   systemctl is-active docker nginx nti-host-firewall
   for p in healthz db-check notes; do
     code=$(curl -sS --max-time 10 --cacert /etc/nginx/nti-ssl/nti.crt -o /dev/null -w '%{http_code}' "https://127.0.0.1/$p")
     echo "$p $code"
     test "$code" = 200
   done
   echo BOOTSTRAP_OK
   exit 0
 fi
 sleep 5
done
exit 1"""
    cid=ssm.send_command(InstanceIds=[instance],DocumentName='AWS-RunShellScript',Parameters={'commands':[script],'executionTimeout':['700']})['Command']['CommandId']
    print('SSM',cid)
    def done():
        try: v=ssm.get_command_invocation(InstanceId=instance,CommandId=cid)
        except ssm.exceptions.InvocationDoesNotExist: return False
        if v['Status'] in ('Pending','InProgress','Delayed'): return False
        print(v['StandardOutputContent'],v['StandardErrorContent'][:500])
        require(v['Status']=='Success' and 'BOOTSTRAP_OK' in v['StandardOutputContent'],'Canary bootstrap failed')
        return True
    wait(done,740,'SSM')
    return True
def main():
    print('===== NTI ASG + HTTPS =====')
    init()
    g=group()
    require(stable(g) and g['LaunchTemplate']['LaunchTemplateId']==T and g['HealthCheckType']=='ELB','ASG changed')
    tgs={t['TargetGroupName']:t for t in elb.describe_target_groups(Names=['nti-app-tg','nti-app-tg-https'])['TargetGroups']}
    a,b=tgs['nti-app-tg'],tgs['nti-app-tg-https']
    old,new=a['TargetGroupArn'],b['TargetGroupArn']
    require(a['LoadBalancerArns']==b['LoadBalancerArns'] and len(a['LoadBalancerArns'])==1 and b['HealthCheckPath']=='/healthz' and b['Protocol']=='HTTPS','TG mismatch')
    lb=a['LoadBalancerArns'][0]
    listener=next(l for l in elb.describe_listeners(LoadBalancerArn=lb)['Listeners'] if l['Port']==443 and l['Protocol']=='HTTPS')['ListenerArn']
    def weights():
        actions=elb.describe_listeners(ListenerArns=[listener])['Listeners'][0]['DefaultActions']
        require(len(actions)==1 and actions[0]['Type']=='forward','Listener changed')
        cfg=actions[0]['ForwardConfig']
        require(not cfg.get('TargetGroupStickinessConfig',{}).get('Enabled'),'Stickiness changed')
        return {i['TargetGroupArn']:i['Weight'] for i in cfg['TargetGroups']}
    def route(n):
        elb.modify_listener(ListenerArn=listener,DefaultActions=[dict(Type='forward',ForwardConfig=dict(TargetGroups=[dict(TargetGroupArn=old,Weight=100-n),dict(TargetGroupArn=new,Weight=n)]))])
        wait(lambda: weights()=={old:100-n,new:n},60,'Listener')
        print('HTTP / HTTPS',100-n,n)
    def healthy():
        require(stable(group()) and health(old,80) and health(new,443),'ASG or health changed')
    start=weights()
    require(health(old,80),'HTTP fallback unhealthy')
    if sys.argv[1:]==['--rollback-traffic']:
        require(set(start)=={old,new},'Unknown listener')
        route(0)
        return
    require(not sys.argv[1:],'Unknown option')
    healthy()
    if start=={old:0,new:100} and new in g['TargetGroupARNs']:
        print('Already routed to HTTPS')
        return
    require(start=={old:100,new:0} and set(g['TargetGroupARNs'])=={old},'Unexpected baseline, no changes')
    require(all(r['IsDefault'] for r in elb.describe_rules(ListenerArn=listener)['Rules']),'Non-default routing rules need review')
    def nets(ids):
        return {s['CidrBlock'] for s in ec.describe_subnets(SubnetIds=ids)['Subnets']}
    subnets=g['VPCZoneIdentifier'].split(',')
    alb=elb.describe_load_balancers(LoadBalancerArns=[lb])['LoadBalancers'][0]
    require(nets(subnets)=={'10.20.2.0/24','10.20.4.0/24'} and nets([z['SubnetId'] for z in alb['AvailabilityZones']])=={'10.20.1.0/24','10.20.3.0/24'},'Subnet change')
    db=ec.describe_instances(InstanceIds=['i-03bb07e3ac70e5d95'])['Reservations'][0]['Instances'][0]
    require(db['PrivateIpAddress']=='10.20.4.36' and db['State']['Name']=='running','DB changed')
    base=ec.describe_launch_template_versions(LaunchTemplateId=T,Versions=[g['LaunchTemplate']['Version']])['LaunchTemplateVersions'][0]
    data=base['LaunchTemplateData']
    require('IamInstanceProfile' in data and not data.get('DisableApiTermination') and not data.get('InstanceMarketOptions'),'Inspect launch template first')
    ni=data.get('NetworkInterfaces',[])
    require(not ni or (len(ni)==1 and ni[0]['DeviceIndex']==0 and not ni[0].get('NetworkInterfaceId') and not ni[0].get('PrivateIpAddress')),'Unexpected interfaces')
    require(set(ni[0].get('Groups',[]) if ni else data.get('SecurityGroupIds',[]))=={'sg-002cfdf66b055cd7d'},'Unexpected SG')
    require(all('Ebs' not in m or (m['Ebs'].get('DeleteOnTermination',True) and not m['Ebs'].get('SnapshotId')) for m in data.get('BlockDeviceMappings',[])),'Review disks')
    token=uuid.uuid4().hex
    folder=P.home()/'nti-backups'/('asg-'+token[:10])
    folder.mkdir(mode=0o700,parents=True)
    print('Backup',folder)
    (folder/'before.json').write_text(json.dumps([g,base,start],default=str,indent=2))
    boot=payload()
    version=str(ec.create_launch_template_version(LaunchTemplateId=T,SourceVersion=str(base['VersionNumber']),ClientToken=token,VersionDescription='NTI Docker TLS '+token[:10],LaunchTemplateData={'UserData':boot})['LaunchTemplateVersion']['VersionNumber'])
    lt=dict(LaunchTemplateId=T,Version=version)
    print('New version',version,'default unchanged')
    opts=dict(LaunchTemplate=lt,MinCount=1,MaxCount=1,ClientToken=token,InstanceInitiatedShutdownBehavior='terminate',TagSpecifications=[dict(ResourceType='instance',Tags=[dict(Key='Name',Value='nti-isolated-test-'+token[:10])])])
    if ni:
        opts['NetworkInterfaces']=[dict(DeviceIndex=0,SubnetId=subnets[0],Groups=ni[0]['Groups'],AssociatePublicIpAddress=False,DeleteOnTermination=True)]
    else: opts['SubnetId']=subnets[0]
    require(not data.get('DisableApiStop') and not data.get('HibernationOptions',{}).get('Configured'),'Review shutdown settings')
    print('Starting isolated test',token)
    instance=ec.run_instances(**opts)['Instances'][0]['InstanceId']
    require(instance not in EXPECTED,'Invalid test ID')
    print('TEMP INSTANCE',instance)
    try:
        wait(lambda:ready(instance),420,'SSM registration')
    finally:
        print('Terminating test instance',instance)
        ec.terminate_instances(InstanceIds=[instance])
        ec.get_waiter('instance_terminated').wait(InstanceIds=[instance],WaiterConfig={'Delay':10,'MaxAttempts':35})
        print('CANARY TERMINATED')
    healthy()
    require(weights()==start and group()['LaunchTemplate']==g['LaunchTemplate'] and group()['TargetGroupARNs']==[old],'Baseline changed')
    grace=max(900,g['HealthCheckGracePeriod'])
    update=False
    attach=False
    traffic=False
    try:
        update=True
        asg.update_auto_scaling_group(AutoScalingGroupName=A,LaunchTemplate=lt,HealthCheckGracePeriod=grace)
        wait(lambda:group()['LaunchTemplate']['Version']==version,80,'Template')
        attach=True
        asg.attach_load_balancer_target_groups(AutoScalingGroupName=A,TargetGroupARNs=[new])
        def attached():
            items=asg.describe_load_balancer_target_groups(AutoScalingGroupName=A)['LoadBalancerTargetGroups']
            print('ASG attachments',[(i['LoadBalancerTargetGroupARN'],i['State']) for i in items])
            return all(any(i['LoadBalancerTargetGroupARN']==tg and i['State']=='InService' for i in items) for tg in (old,new))
        wait(attached,240,'Attachment')
        prev=0
        for n in [10,100]:
            healthy()
            require(weights()=={old:100-prev,new:prev},'Concurrent listener change')
            traffic=True
            route(n)
            time.sleep(55)
            healthy()
            require(weights()=={old:100-n,new:n},'Route drift')
            prev=n
        print('HTTPS 100% | HTTP 0% | ASG template',version,'| grace',grace)
        print('AWS TARGET HEALTH VERIFIED - PUBLIC URL NOT TESTED')
    except BaseException:
        print('ATTEMPTING ROLLBACK')
        if traffic:
            require(weights() in [start,{old:90,new:10},{old:0,new:100}] and health(old,80),'Check traffic manually')
            route(0)
        if attach and new in group()['TargetGroupARNs']:
            asg.detach_load_balancer_target_groups(AutoScalingGroupName=A,TargetGroupARNs=[new])
        if update and group()['LaunchTemplate']['Version']==version:
            asg.update_auto_scaling_group(AutoScalingGroupName=A,LaunchTemplate={'LaunchTemplateId':T,'Version':g['LaunchTemplate']['Version']},HealthCheckGracePeriod=g['HealthCheckGracePeriod'])
        print('Rollback requests submitted, check AWS state')
        raise
def stop(*args): raise KeyboardInterrupt()
signal.signal(signal.SIGTERM,stop)
signal.signal(signal.SIGHUP,stop)
main()
PY
