import sys,json,os,subprocess,pyarrow.parquet as pq
from huggingface_hub import HfFileSystem
cfg,lang,n=sys.argv[1],sys.argv[2],int(sys.argv[3]); fs=HfFileSystem()
fp=sorted(fs.glob(f'datasets/google/fleurs@refs/convert/parquet/{cfg}/test/*.parquet'))[0]
f=pq.ParquetFile(fs.open(fp,block_size=4<<20)); g=f.read_row_group(0,columns=['audio','transcription','raw_transcription']).to_pylist(); d=f'data/fl_{lang}'; os.makedirs(d,exist_ok=True); out=[]
for i,r in enumerate(g[:n]):
    p=f'{d}/{i:03d}'; open(p+'.src','wb').write(r['audio']['bytes']); subprocess.run(['ffmpeg','-loglevel','error','-y','-i',p+'.src','-ar','16000','-ac','1','-c:a','pcm_s16le',p+'.wav'],check=True); os.remove(p+'.src'); out.append({'lang':lang,'wav':p+'.wav','ref':r['raw_transcription']})
json.dump(out,open(f'data/fl_{lang}.json','w'),ensure_ascii=False,indent=0); print(cfg,f.metadata.num_row_groups,len(g),len(out))
