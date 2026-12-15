#!/usr/bin/env python3
"""FLOP Testnet keyless RPC. Run with python3 -I as a Docker user on Linux amd64."""
import argparse, hashlib, json, os, pathlib, platform, re, shutil, socket, subprocess, sys, tarfile, time
from pathlib import Path
G=1024**3
URL='https://snapshots.flop.network/testnet/pruned/'
REF='https://testnet.flop.network'
GEN='0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800'
IMG='ghcr.io/flop-labs/flop-core/node-testnet:v0.1.713@sha256:cc97df2023ae4b340bbbe02a1fd99e0153e509edeae7ab6f51a7b661c3c82b18'
SPEC='https://github.com/flop-labs/network/releases/download/testnet%2Fv0.1.0-early.1/flop_testnet-918abd58fb16306b.raw.json'
SHA='485ecb44635609ab261ea3002c3c9fdc7a5dab38caf28a86f654cadf443893be'
def need(ok,msg):
 if not ok:raise SystemExit(msg)
def out(*argv):return subprocess.check_output(argv,text=True).strip()
def curl(url,*args):
 return ['curl','-q','-fsSL','--proto','=https','--proto-redir','=https','--connect-timeout','15','--retry','3',*args,url]
def rpc(url,method,*params):
 payload=json.dumps(dict(jsonrpc='2.0',id=1,method=method,params=params))
 opts=['--noproxy','*','-H','Host: localhost:9944'] if url!=REF else []
 return json.loads(out(*curl(url,*opts,'--max-time','20','-H','Content-Type: application/json','-d',payload)))['result']
def digest(p):
 h=hashlib.sha256()
 with p.open('rb') as f:
  for b in iter(lambda:f.read(2**20),b''):h.update(b)
 return h.hexdigest()
def manifest():
 m=json.loads(out(*curl(URL+'latest.json','--max-time','30','--max-filesize','1048576')))
 need(m['schema']=='flop.rpc-snapshot.v1' and m['genesis_hash']==GEN and m['pruning']=='pruned-1000','Unexpected snapshot type')
 n=m['finalized_at_least']
 need(type(n)==int and n>0 and re.fullmatch(r'[0-9]{8}T[0-9]{6}Z-'+str(n),m['name']),'Invalid snapshot name')
 parts=m['parts']
 need(1<=len(parts)<=64 and sum(i['bytes'] for i in parts)==m['total_bytes']<=120*G,'Invalid total')
 for j,i in enumerate(parts):
  suffix='a'+chr(97+j//26)+chr(97+j%26)
  need(i['file']=='db.tar.zst.'+suffix and type(i['bytes'])==int and 0<i['bytes']<=8*G and re.fullmatch('[0-9a-f]{64}',i['sha256']),'Unexpected part')
 need(rpc(REF,'chain_getBlockHash',0)==GEN and re.fullmatch('0x[0-9a-f]{64}',m['finalized_hash']) and rpc(REF,'chain_getBlockHash',n)==m['finalized_hash'],'Snapshot hash mismatch')
 return m
def space(root,n=0):
 need(shutil.disk_usage(root).free>=100*G+n,'Disk reserve of 100 GiB would be crossed')
def extract(parts,root):
 db=root/'data/chains/flop_testnet/db'
 db.mkdir(parents=True)
 total=0
 with subprocess.Popen(['cat','--',*parts],stdout=subprocess.PIPE) as cat, subprocess.Popen(['zstd','-dc'],stdin=cat.stdout,stdout=subprocess.PIPE) as proc:
  cat.stdout.close()
  try:
   with tarfile.open(fileobj=proc.stdout,mode='r|') as tf:
    for j,x in enumerate(tf):
     if x.isdir() and x.name=='full':(db/'full').mkdir(exist_ok=True);continue
     need(x.isfile() and re.fullmatch(r'full/[a-zA-Z0-9_.-]+',x.name) and not x.name.endswith(('/.','/..')) and 0<=x.size<=50*G,'Unsafe tar member')
     total+=x.size
     need(j<300000 and total<=200*G,'Unpacked size limit exceeded')
     space(root,x.size)
     (db/'full').mkdir(exist_ok=True)
     with (db/x.name).open('xb') as f:shutil.copyfileobj(tf.extractfile(x),f,2**20)
   while proc.stdout.read(2**20):pass
  except BaseException:
   proc.kill();raise
  need(proc.wait()==0 and cat.wait()==0,'snapshot stream failed')
 cur=(db/'full/CURRENT').read_text().strip()
 need(re.fullmatch('MANIFEST-[0-9]+',cur) and (db/'full'/cur).is_file(),'Incomplete RocksDB')
def verify(port):
 local='http://127.0.0.1:'+str(port)
 start=None
 for i in range(480):
  try:
   h=rpc(local,'system_health')
   need(rpc(local,'chain_getBlockHash',0)==GEN,'Wrong genesis')
   def final(u):return int(rpc(u,'chain_getHeader',rpc(u,'chain_getFinalizedHead'))['number'],16)
   f=final(local); r=final(REF); at=min(f,r)
   hh=rpc(local,'chain_getBlockHash',at)
   need(hh and hh==rpc(REF,'chain_getBlockHash',at),'Finalized hash mismatch')
   print('finalized',f,'reference',r,'peers',h['peers'],'syncing',h['isSyncing'],flush=True)
   if abs(r-f)<=5 and h['peers'] and not h['isSyncing']:
    if start is None:start=f
    if f>=start+25:return
   else:start=None
  except (subprocess.CalledProcessError,KeyError,TypeError,ValueError):start=None
  time.sleep(30)
 sys.exit('Sync not verified within 4 hours. Check container and retry --check. No existing RPC was switched.')
def main():
 a=argparse.ArgumentParser(description=__doc__)
 a.add_argument('--dir',type=Path,required=True,help='NEW directory on an already mounted SSD')
 a.add_argument('--pruning',type=int,default=5000,choices=[2000,5000,10000])
 a.add_argument('--ram',type=int,default=40,help='GiB, 10000 requires explicit experimental budget >=64')
 a.add_argument('--port',type=int,default=19949)
 a.add_argument('--plan',action='store_true')
 a.add_argument('--check',action='store_true')
 o=a.parse_args()
 need(1024<=o.port<=65535,'Port out of range')
 if o.check:return verify(o.port)
 os.umask(0o077)
 need(platform.machine()=='x86_64' and os.getuid()!=0,'Use a non-root Linux amd64 Docker account')
 root=o.dir.absolute()
 if root.is_relative_to('/mnt') or root.is_relative_to('/media'):
  need(any(p.is_mount() for p in root.parents if p!=Path('/')),'Expected a mounted data disk')
 need(root.parent.is_dir() and not os.path.lexists(root) and not any(c in str(root) for c in ',:\n'),'Choose a new directory under an existing mount')
 need(all(shutil.which(x) for x in ('curl','docker','zstd')),'Requires Docker, curl and zstd')
 need(o.ram>=(64 if o.pruning==10000 else 40),'Insufficient requested RAM. 10000 is experimental.')
 available=int(re.search(r'MemAvailable:\s+(\d+)',Path('/proc/meminfo').read_text())[1])*1024
 need(available>=(o.ram+12)*G,'Not enough available RAM plus 12 GiB host reserve')
 name='flop-snapshot-'+str(o.port)
 need(name not in out('docker','ps','-a','--format','{{.Names}}').splitlines(),'Container already exists')
 with socket.socket() as s:s.bind(('127.0.0.1',o.port))
 m=manifest()
 space(root.parent,m['total_bytes']+100*G)
 print(m['name'],root,'free GiB',shutil.disk_usage(root.parent).free//G,'pruning',o.pruning,'memory GiB',o.ram,flush=True)
 if o.plan:return
 need(shutil.disk_usage('/').free>=20*G,'Check free space on OS disk')
 root.mkdir(mode=0o700)
 (root/'manifest.json').write_text(json.dumps(m))
 spec=root/'chain.raw.json'
 subprocess.run(curl(SPEC,'--max-filesize','100000000','-o',str(spec)),check=True)
 need(digest(spec)==SHA,'Wrong spec')
 parts=[]
 for item in m['parts']:
  p=root/item['file'];space(root,item['bytes'])
  subprocess.run(curl(URL+m['name']+'/'+p.name,'--max-filesize',str(item['bytes']),'-o',str(p)),check=True)
  need(p.stat().st_size==item['bytes'] and digest(p)==item['sha256'],'Bad snapshot part')
  parts.append(str(p))
 extract(parts,root)
 space(root)
 n=str(o.pruning);mem=str(o.ram)+'g'
 subprocess.run(['docker','run','-d','--name',name,'--user',str(os.getuid())+':'+str(os.getgid()),'--read-only','--cap-drop','ALL','--security-opt','no-new-privileges','--tmpfs','/tmp:mode=1777,size=1g','--restart','no','--stop-timeout','100','--log-opt','max-size=20m','--log-opt','max-file=3','--cpus','4','--memory',mem,'--memory-swap',mem,'-p','127.0.0.1:'+str(o.port)+':9944','-v',str(spec)+':/spec.json:ro','-v',str(root/'data')+':/data','--entrypoint','/usr/local/bin/zkv-relay',IMG,'--chain','/spec.json','--base-path','/data','--database','rocksdb','--sync','full','--state-pruning',n,'--blocks-pruning',n,'--pool-type','single-state','--trie-cache-size','1073741824','--db-cache','2048','--rpc-external','--rpc-methods','safe','--no-prometheus','--no-telemetry','--no-mdns'],check=True)
 verify(o.port)
 print('Verified keyless observer on loopback.',name,'No worker configuration changed.')
if __name__=='__main__':main()

