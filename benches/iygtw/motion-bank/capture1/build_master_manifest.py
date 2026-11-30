#!/usr/bin/env python3
import json, sys
from pathlib import Path
def load(p): return [json.loads(x) for x in Path(p).read_text().splitlines() if x]
def main(root, out):
    cmu=load(Path(root)/'cmu_bulk_inventory.jsonl'); hold=load(Path(root)/'hold_inventory_all_original.jsonl')
    def summary(rows):
        unique={r['content_hash']:r for r in rows if r['quality_status'] != 'screen_reject'}
        return {'records':len(rows),'accepted':sum(r['quality_status'] != 'screen_reject' for r in rows),'unique_content':len(unique),'unique_hours':round(sum(r['duration_s'] for r in unique.values())/3600,6)}
    result={'schema':'motion-bank-v1','sources':{'cmu':summary(cmu),'hold':summary(hold)},'inventory_jsonl':['cmu_bulk_inventory.jsonl','hold_inventory_all_original.jsonl'],'fields':['clip_id','source_asset','file_member/file','skeleton_member','performer_or_subject','subject_group_split','split','fps','nominal_fps','fps_provenance','frames','frame_start','frame_end_exclusive','duration_s','source_duration_s','label','family','content_hash','quality_status','finite','physically_plausible','unique_content','duplicate_group_size','license','evidence_note']}
    Path(out).write_text(json.dumps(result,indent=2,sort_keys=True)+'\n'); print(json.dumps(result,sort_keys=True))
if __name__=='__main__': main(sys.argv[1],sys.argv[2])
