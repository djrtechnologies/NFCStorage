#!/usr/bin/env python3
# Build the GlobalPlatform LOAD payload.
from pathlib import Path
from zipfile import ZipFile
import hashlib,json
cap=Path('App/Resources/NFCStorage.cap')
order=['Header','Directory','Import','Applet','Class','Method','StaticField','Export','ConstantPool','RefLocation']
with ZipFile(cap) as z:
    contents={Path(n).name:z.read(n) for n in z.namelist()}
    load=b''.join(contents[n+'.cap'] for n in order if n+'.cap' in contents)
n=len(load)
length=bytes([n]) if n<128 else bytes([0x82,n>>8,n&255])
Path('App/Resources/NFCStorage.load').write_bytes(b'\xc4'+length+load)
Path('App/Resources/AppletBuild.json').write_text(json.dumps({'packageAID':'F04E464353544F524502','appletAID':'F04E464353544F52450201','version':'2.0','javaCard':'3.0.5','sha256':hashlib.sha256(cap.read_bytes()).hexdigest(),'loadBytes':n},indent=2)+'\n')
