import json,sys
from pathlib import Path
CASES=[('cmu-16-03-jump','cmu/16_03','high jump; locomotion with airborne phase','jumping_landing'),('cmu-82-15-hard-negative','cmu/82_15','90TwistsFall protocol; native audit shows upright walking/leaning, not an observed floor recovery','protocol_hard_negative'),('cmu-140-04-recovery','cmu/140_04','getting up from ground; observed recovery candidate','floor_recovery'),('cmu-107-01-locomotion','cmu/107_01','walking with obstacles 1 source group; stills demonstrate locomotion only','locomotion_only')]
AUDIT={'cmu/82_15':{'pelvis_y_min':15.5381,'pelvis_y_max':16.3527,'head_y_min':25.5212,'head_y_max':26.6216,'upright_tilt_deg_min':0.8295,'upright_tilt_deg_max':12.644,'max_tilt_time_s':4.875},'cmu/140_04':{'pelvis_y_min':1.5834,'pelvis_y_max':15.612,'head_y_min':2.085,'head_y_max':24.2387,'upright_tilt_deg_min':0.5155,'upright_tilt_deg_max':94.787,'max_tilt_time_s':0.0917}}
def main(inv,out):
 rows={json.loads(x)['clip_id']:json.loads(x) for x in Path(inv).read_text().splitlines()}
 with open(out,'w') as f:
  for case,clip,desc,label in CASES:
   r=rows[clip]; f.write(json.dumps({'case_id':case,'clip_id':clip,'label':label,'description':desc,'native_source':r['source_asset'],'frame_start':r['frame_start'],'frame_end_exclusive':r['frame_end_exclusive'],'frames':r['frames'],'fps':r['fps'],'duration_s':r['duration_s'],'content_hash':r['content_hash'],'native_audit':AUDIT.get(clip),'visual_views':['front_fixed_camera','side_fixed_camera'],'unsupported_claims':['no contact event inferred from trajectory stills']},sort_keys=True)+'\n')
if __name__=='__main__':main(sys.argv[1],sys.argv[2])
