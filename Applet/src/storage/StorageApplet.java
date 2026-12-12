// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Dylan Ross.
package storage;

import javacard.framework.*;
import javacardx.apdu.ExtendedLength;
import javacard.security.MessageDigest;
import javacard.security.RandomData;

public final class StorageApplet extends Applet implements ExtendedLength {
    private final Bank[] banks = new Bank[64];
    private short bankCount;
    private short totalBlocks;
    private byte active;
    private boolean staging;
    private short generation;
    private final short[] lengths = new short[2];
    private final byte[] hash0 = new byte[32], hash1 = new byte[32];
    private final byte[] bits0 = new byte[128], bits1 = new byte[128];
    private final byte[] identity = new byte[16];
    private final short[] available = JCSystem.makeTransientShortArray((short)2, JCSystem.CLEAR_ON_DESELECT);
    private final byte[] scratch = JCSystem.makeTransientByteArray((short)160, JCSystem.CLEAR_ON_DESELECT);
    private final MessageDigest digest = MessageDigest.getInstance(MessageDigest.ALG_SHA_256, false);

    public static void install(byte[] b, short off, byte len) { new StorageApplet(b, off); }
    private StorageApplet(byte[] b, short off) {
        for (short i=0; i<2; i++) { banks[i] = new Bank((short)4096); bankCount++; }
        totalBlocks=32;
        RandomData.getInstance(RandomData.ALG_SECURE_RANDOM).generateData(identity,(short)0,(short)16);
        register(b,(short)(off+1),b[off]);
    }
    private byte[] hash(byte slot) { return slot == 0 ? hash0 : hash1; }
    private byte[] bits(byte slot) { return slot == 0 ? bits0 : bits1; }
    private byte other() { return (byte)(1-active); }
    private void require(boolean condition, short sw) { if (!condition) ISOException.throwIt(sw); }
    private boolean bit(byte[] bitmap, short block) { return (bitmap[(short)(block >> 3)] & (byte)(1 << (block & 7))) != 0; }
    private short receive(APDU apdu) {
        short count = apdu.setIncomingAndReceive(), expected = apdu.getIncomingLength(), at = count;
        require(expected <= 240, ISO7816.SW_WRONG_LENGTH);
        while (at < expected) { count = apdu.receiveBytes((short)(apdu.getOffsetCdata()+at)); require(count > 0,ISO7816.SW_WRONG_LENGTH); at += count; }
        return at;
    }
    public void process(APDU apdu) {
        if (selectingApplet()) return;
        byte[] b = apdu.getBuffer();
        require(b[0] == (byte)0x80,ISO7816.SW_CLA_NOT_SUPPORTED);
        byte instruction = b[1];
        if (instruction == 0x10) { info(apdu); return; }
        if (instruction == 0x30) { grow(); return; }
        if (instruction == 0x13) { capabilities(apdu); return; }
        if (instruction == 0x25 || instruction == 0x26) { receiveBulk(apdu,instruction); return; }
        short n = receive(apdu), p = apdu.getOffsetCdata();
        switch (instruction) {
        case 0x11: {
            require(n == 2 && (b[2] == 0 || b[2] == 1),ISO7816.SW_WRONG_LENGTH);
            byte slot = b[2] == 0 ? active : other();
            require(b[2] == 0 || staging,ISO7816.SW_CONDITIONS_NOT_SATISFIED);
            short offset = Util.getShort(b,p), le = apdu.setOutgoing();
            require(offset >= 0 && le > 0 && le <= 4096 && offset <= (short)(lengths[slot]-le),ISO7816.SW_WRONG_P1P2);
            apdu.setOutgoingLength(le); apdu.sendBytesLong(banks[0].bytes,(short)((short)(slot*2048)+offset),le); return;
        }
        case 0x12: {
            require(n == 3,ISO7816.SW_WRONG_LENGTH);
            short block = Util.getShort(b,p), offset = (short)(b[(short)(p+2)] & 255), le = apdu.setOutgoing();
            checkRange(block,offset,le);
            apdu.setOutgoingLength(le); apdu.sendBytesLong(banks[(short)(block >> 4)].bytes,(short)(((block & 15)<<8)+offset),le); return;
        }
        case 0x14: {
            require(n == 3,ISO7816.SW_WRONG_LENGTH);
            short block=Util.getShort(b,p), offset=(short)(b[(short)(p+2)] & 255), le=apdu.setOutgoing();
            checkBulkRange(block,offset,le,false);
            apdu.setOutgoingLength(le);
            apdu.sendBytesLong(banks[(short)(block >> 4)].bytes,(short)(((block & 15)<<8)+offset),le);return;
        }
        case 0x20: begin(b,p,n); return;
        case 0x21: {
            require(staging && n > 2,ISO7816.SW_CONDITIONS_NOT_SATISFIED);
            short offset = Util.getShort(b,p), length = (short)(n-2);
            require(offset >= 0 && offset <= (short)(lengths[other()]-length),ISO7816.SW_WRONG_P1P2);
            Util.arrayCopyNonAtomic(b,(short)(p+2),banks[0].bytes,(short)((short)(other()*2048)+offset),length); return;
        }
        case 0x22: {
            require(staging && n > 3,ISO7816.SW_CONDITIONS_NOT_SATISFIED);
            short block=Util.getShort(b,p), offset=(short)(b[(short)(p+2)] & 255), length=(short)(n-3);
            checkRange(block,offset,length);
            require(!bit(bits(active),block) && bit(bits(other()),block),ISO7816.SW_CONDITIONS_NOT_SATISFIED);
            Util.arrayCopyNonAtomic(b,(short)(p+3),banks[(short)(block >> 4)].bytes,(short)(((block & 15)<<8)+offset),length); return;
        }
        case 0x23: commit(b,p,n); return;
        case 0x24: require(n == 0,ISO7816.SW_WRONG_LENGTH); staging=false; return;
        default: ISOException.throwIt(ISO7816.SW_INS_NOT_SUPPORTED);
        }
    }
    private void capabilities(APDU apdu) {
        byte[] b=apdu.getBuffer();b[0]='N';b[1]='F';b[2]='B';b[3]='2';b[4]=1;
        Util.setShort(b,(short)5,(short)4096);Util.setShort(b,(short)7,(short)4096);b[9]=1;
        apdu.setOutgoingAndSend((short)0,(short)10);
    }
    private void checkBulkRange(short block,short offset,short length,boolean writing) {
        require(block>=16 && block<totalBlocks && offset>=0 && offset<256 && length>0 && length<=4096,ISO7816.SW_WRONG_P1P2);
        short start=(short)(((block & 15)<<8)+offset);
        require(length<=(short)(banks[(short)(block>>4)].bytes.length-start),ISO7816.SW_WRONG_P1P2);
        if(writing) {
            require(staging,ISO7816.SW_CONDITIONS_NOT_SATISFIED);
            short last=(short)(block+(short)((short)(offset+length-1)>>8));
            for(short next=block;next<=last;next++) {
                require(!bit(bits(active),next) && bit(bits(other()),next),ISO7816.SW_CONDITIONS_NOT_SATISFIED);
            }
        }
    }
    private void receiveBulk(APDU apdu,byte instruction) {
        byte[] b=apdu.getBuffer();short count=apdu.setIncomingAndReceive(), p=apdu.getOffsetCdata();
        short total=apdu.getIncomingLength(),header=(short)(instruction==0x25 ? 3 : 2);
        require(total>header && total<=(short)(4096+header),ISO7816.SW_WRONG_LENGTH);
        short held=count;
        while(held<header) {
            short got=apdu.receiveBytes((short)(p+held));require(got>0,ISO7816.SW_WRONG_LENGTH);held+=got;
        }
        short length=(short)(total-header),target;byte bank;
        if(instruction==0x25) {
            short block=Util.getShort(b,p),offset=(short)(b[(short)(p+2)] & 255);
            checkBulkRange(block,offset,length,true);bank=(byte)(block>>4);target=(short)(((block & 15)<<8)+offset);
        } else {
            target=Util.getShort(b,p);byte slot=other();bank=0;
            require(staging && target>=0 && target<=(short)(lengths[slot]-length),ISO7816.SW_CONDITIONS_NOT_SATISFIED);
            target+=(short)(slot*2048);
        }
        short copied=(short)(held-header);
        if(copied>0) Util.arrayCopyNonAtomic(b,(short)(p+header),banks[bank].bytes,target,copied);
        while(copied<length) {
            short got=apdu.receiveBytes(p);require(got>0 && got<=(short)(length-copied),ISO7816.SW_WRONG_LENGTH);
            Util.arrayCopyNonAtomic(b,p,banks[bank].bytes,(short)(target+copied),got);copied+=got;
        }
    }
    private void checkRange(short block, short offset, short length) {
        require(block >= 16 && block < totalBlocks && length > 0 && length <= 224 && offset >= 0 && (short)(offset+length) <= 256,ISO7816.SW_WRONG_P1P2);
    }
    private void info(APDU apdu) {
        byte[] b=apdu.getBuffer(); b[0]='N';b[1]='F';b[2]='C';b[3]='1';b[4]=2;
        Util.setShort(b,(short)5,totalBlocks); Util.setShort(b,(short)7,generation);
        Util.setShort(b,(short)9,lengths[active]); Util.setShort(b,(short)11,staging ? lengths[other()] : (short)0);
        Util.arrayCopyNonAtomic(hash(active),(short)0,b,(short)13,(short)32);
        if (staging) Util.arrayCopyNonAtomic(hash(other()),(short)0,b,(short)45,(short)32);
        else Util.arrayFillNonAtomic(b,(short)45,(short)32,(byte)0);
        Util.arrayCopyNonAtomic(identity,(short)0,b,(short)77,(short)16);
        apdu.setOutgoingAndSend((short)0,(short)93);
    }
    private void begin(byte[] b, short p, short n) {
        require(n == 164,ISO7816.SW_WRONG_LENGTH);
        short length=Util.getShort(b,(short)(p+32)), base=Util.getShort(b,(short)(p+34));
        require(base==generation && generation != (short)-1 && length>=8 && length<=2048,ISO7816.SW_CONDITIONS_NOT_SATISFIED);
        if (staging) {
            require(lengths[other()]==length && Util.arrayCompare(hash(other()),(short)0,b,p,(short)32)==0 && Util.arrayCompare(bits(other()),(short)0,b,(short)(p+36),(short)128)==0,ISO7816.SW_CONDITIONS_NOT_SATISFIED);
            return;
        }
        for (short block=0;block<1024;block++) {
            if (block<16 || block >= totalBlocks) require((b[(short)(p+36+(block>>3))] & (byte)(1<<(block&7)))==0,ISO7816.SW_WRONG_DATA);
        }
        Util.arrayCopyNonAtomic(b,p,hash(other()),(short)0,(short)32);
        Util.arrayCopyNonAtomic(b,(short)(p+36),bits(other()),(short)0,(short)128);
        lengths[other()]=length;
        staging=true;
    }
    private void commit(byte[] b, short p, short n) {
        require(staging && n==32 && Util.arrayCompare(b,p,hash(other()),(short)0,(short)32)==0,ISO7816.SW_CONDITIONS_NOT_SATISFIED);
        byte slot=other(); byte[] meta=banks[0].bytes;short base=(short)(slot*2048);
        digest.reset(); digest.doFinal(meta,base,lengths[slot],scratch,(short)0);
        require(Util.arrayCompare(scratch,(short)0,hash(slot),(short)0,(short)32)==0,ISO7816.SW_DATA_INVALID);
        validateManifest(meta,base,lengths[slot],bits(slot));
        JCSystem.beginTransaction(); active=slot; generation++; staging=false; JCSystem.commitTransaction();
    }
    private void validateManifest(byte[] m,short base,short length,byte[] target) {
        require(m[base]=='N' && m[(short)(base+1)]=='F' && m[(short)(base+2)]=='S' && m[(short)(base+3)]=='2' && Util.getShort(m,(short)(base+4))==(short)(generation+1),ISO7816.SW_DATA_INVALID);
        short count=Util.getShort(m,(short)(base+6)), at=(short)(base+8);short end=(short)(base+length);
        require(count>=0 && count<=128,ISO7816.SW_DATA_INVALID);
        Util.arrayFillNonAtomic(scratch,(short)32,(short)128,(byte)0);
        for (short i=0;i<count;i++) {
            require(at <= (short)(end-16),ISO7816.SW_DATA_INVALID);
            byte flags=m[(short)(at+4)]; short names=(short)(m[(short)(at+5)] & 255), blocks=Util.getShort(m,(short)(at+14));
            require((flags==0 || flags==1) && names>0 && names<=120 && blocks>=0 && blocks<=1024,ISO7816.SW_DATA_INVALID);
            at=(short)(at+16+names);
            if(flags==0) at=(short)(at+32); else require(blocks==0,ISO7816.SW_DATA_INVALID);
            require(at<=end && blocks <= (short)((short)(end-at)/(short)2),ISO7816.SW_DATA_INVALID);
            for(short k=0;k<blocks;k++) {
                short block=Util.getShort(m,at);at=(short)(at+2);
                require(block>=16 && block<totalBlocks,ISO7816.SW_DATA_INVALID);
                short index=(short)(32+(block>>3));byte mask=(byte)(1<<(block&7));
                require((scratch[index]&mask)==0,ISO7816.SW_DATA_INVALID);scratch[index]|=mask;
            }
        }
        require(at==end && Util.arrayCompare(scratch,(short)32,target,(short)0,(short)128)==0,ISO7816.SW_DATA_INVALID);
    }
    private void grow() {
        require(!staging,ISO7816.SW_CONDITIONS_NOT_SATISFIED);
        if(bankCount==64 || banks[(short)(bankCount-1)].bytes.length!=4096) return;
        JCSystem.getAvailableMemory(available,(short)0,JCSystem.MEMORY_TYPE_PERSISTENT);
        short length=4096;
        if(available[0]==0 && available[1]>=0 && available[1]<5280) {
            short usable=(short)(available[1]-1184);
            if(usable<256) return;
            length=(short)((usable>>8)<<8);
        }
        if(JCSystem.isObjectDeletionSupported()) JCSystem.requestObjectDeletion();
        Bank next=new Bank(length);
        JCSystem.beginTransaction();banks[bankCount]=next;bankCount++;totalBlocks+=(short)(length>>8);JCSystem.commitTransaction();
    }
}
