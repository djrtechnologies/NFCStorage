import com.licel.jcardsim.base.Simulator;
import javacard.framework.AID;
import storage.StorageApplet;
import java.io.ByteArrayOutputStream;
import java.security.MessageDigest;
import java.util.Arrays;

public class StorageAppletTest {
    static final Simulator sim=new Simulator();
    static final byte[] aid={(byte)0xF0,0x4E,0x46,0x43,0x53,0x54,0x4F,0x52,0x45,0x02,0x01};
    static int checks;
    static byte[] send(int ins,int p1,byte[] data,int le,int expected) throws Exception {
        ByteArrayOutputStream b=new ByteArrayOutputStream();b.write(0x80);b.write(ins);b.write(p1);b.write(0);
        boolean extended=data.length>255 || le>256;
        if(extended) {
            b.write(0);
            if(data.length>0){b.write(data.length>>8);b.write(data.length&255);b.write(data);}
            if(le>0){b.write(le>>8);b.write(le&255);}
        } else {if(data.length>0){b.write(data.length);b.write(data);}if(le>0)b.write(le&255);}
        byte[] r=sim.transmitCommand(b.toByteArray());int sw=((r[r.length-2]&255)<<8)|(r[r.length-1]&255);
        if(sw!=expected)throw new AssertionError("INS "+Integer.toHexString(ins)+" expected "+Integer.toHexString(expected)+" got "+Integer.toHexString(sw));checks++;
        return Arrays.copyOf(r,r.length-2);
    }
    static byte[] cmd(int ins,byte[] d,int le) throws Exception{return send(ins,0,d,le,0x9000);}
    static byte[] sha(byte[] b)throws Exception{return MessageDigest.getInstance("SHA-256").digest(b);}
    static byte[] manifest(int generation,int block) throws Exception {
        ByteArrayOutputStream b=new ByteArrayOutputStream();b.write(new byte[]{'N','F','S','2',0,(byte)generation,0,(byte)(block<0?0:1)});
        if(block>=0){ b.write(new byte[]{0,1,0,0,0,1,0,0,0,0,0,0,0,3,0,1,'a'});b.write(sha(new byte[]{1,2,3}));b.write(block>>8);b.write(block&255); }
        return b.toByteArray();
    }
    static byte[] begin(byte[] m,int base,int block)throws Exception{
        ByteArrayOutputStream b=new ByteArrayOutputStream();b.write(sha(m));b.write(m.length>>8);b.write(m.length&255);b.write(base>>8);b.write(base&255);byte[] bits=new byte[128];if(block>=0)bits[block/8]|=1<<(block%8);b.write(bits);return b.toByteArray();
    }
    static void writeMeta(byte[] m)throws Exception {ByteArrayOutputStream b=new ByteArrayOutputStream();b.write(0);b.write(0);b.write(m);cmd(0x21,b.toByteArray(),0);}
    static void check(boolean b){if(!b)throw new AssertionError();checks++;}
    public static void main(String[] args)throws Exception{
        byte[] params=new byte[aid.length+3];params[0]=(byte)aid.length;System.arraycopy(aid,0,params,1,aid.length);
        AID a=new AID(aid,(short)0,(byte)aid.length);sim.installApplet(a,StorageApplet.class,params,(short)0,(byte)params.length);check(sim.selectApplet(a));
        byte[] info=cmd(0x10,new byte[0],93);check(info.length==93);check(info[5]==0 && info[6]==32);check(info[9]==0 && info[10]==0);
        byte[] m=manifest(1,-1), plan=begin(m,0,-1);cmd(0x20,plan,0);cmd(0x20,plan,0);
        send(0x23,0,sha(m),0,0x6984);writeMeta(m);cmd(0x23,sha(m),0);
        check(Arrays.equals(cmd(0x11,new byte[]{0,0},m.length),m));
        byte[] file=manifest(2,16);cmd(0x20,begin(file,1,16),0);cmd(0x22,new byte[]{0,16,0,1,2,3},0);writeMeta(file);cmd(0x23,sha(file),0);
        check(Arrays.equals(cmd(0x12,new byte[]{0,16,0},3),new byte[]{1,2,3}));
        sim.reset();check(sim.selectApplet(a));check(Arrays.equals(cmd(0x11,new byte[]{0,0},file.length),file));
        byte[] next=manifest(3,17);cmd(0x20,begin(next,2,17),0);
        send(0x22,0,new byte[]{0,16,0,9},0,0x6985); // protect the live file
        send(0x20,0,begin(manifest(3,-1),2,-1),0,0x6985); // never steal another plan
        send(0x12,0,new byte[]{0,15,0},3,0x6B00); // protect directory block addresses
        cmd(0x24,new byte[0],0);
        check(Arrays.equals(cmd(0x12,new byte[]{0,16,0},3),new byte[]{1,2,3}));
        check(Arrays.equals(cmd(0x11,new byte[]{0,0},file.length),file));
        byte[] deleted=manifest(3,-1);cmd(0x20,begin(deleted,2,-1),0);writeMeta(deleted);cmd(0x23,sha(deleted),0);
        byte[] reused=manifest(4,16);cmd(0x20,begin(reused,3,16),0);cmd(0x22,new byte[]{0,16,0,4,5,6},0);cmd(0x24,new byte[0],0);
        cmd(0x30,new byte[0],0);
        check(cmd(0x10,new byte[0],93)[6]==32);
        java.lang.reflect.Method getApplet=com.licel.jcardsim.base.SimulatorRuntime.class.getDeclaredMethod("getApplet",AID.class);
        getApplet.setAccessible(true);
        Object applet=getApplet.invoke(com.licel.jcardsim.base.SimulatorSystem.instance(),a);
        java.lang.reflect.Field available=StorageApplet.class.getDeclaredField("available");available.setAccessible(true);
        ((short[])available.get(applet))[0]=1;
        cmd(0x30,new byte[0],0);
        byte[] grown=cmd(0x10,new byte[0],93);check(((grown[5]&255)*256+(grown[6]&255))==48);
        check(Arrays.equals(cmd(0x11,new byte[]{0,0},deleted.length),deleted));
        byte[] caps=cmd(0x13,new byte[0],10);check(caps.length==10 && caps[5]==16 && caps[7]==16);
        byte[] payload=new byte[4096];for(int i=0;i<payload.length;i++)payload[i]=(byte)(i*17+3);
        ByteArrayOutputStream mf=new ByteArrayOutputStream();mf.write(new byte[]{'N','F','S','2',0,4,0,1});
        mf.write(new byte[]{0,1,0,0,0,1,0,0,0,0,0,0,16,0,0,16,'b'});mf.write(sha(payload));
        for(int block=16;block<32;block++){mf.write(block>>8);mf.write(block&255);}
        byte[] big=mf.toByteArray();byte[] descriptor=begin(big,3,-1);
        for(int block=16;block<32;block++)descriptor[36+block/8]|=1<<(block%8);
        byte[] denied=descriptor.clone();denied[36+31/8]&=~(1<<(31%8));cmd(0x20,denied,0);
        byte[] before=cmd(0x12,new byte[]{0,16,0},3);
        ByteArrayOutputStream upload=new ByteArrayOutputStream();upload.write(new byte[]{0,16,0});upload.write(payload);
        send(0x25,0,upload.toByteArray(),0,0x6985);check(Arrays.equals(cmd(0x12,new byte[]{0,16,0},3),before));cmd(0x24,new byte[0],0);
        cmd(0x20,descriptor,0);
        cmd(0x22,new byte[]{0,16,0,99,98,97},0);cmd(0x25,upload.toByteArray(),0);cmd(0x25,upload.toByteArray(),0);
        for(int length:new int[]{256,512,1024,2048,4096})check(Arrays.equals(cmd(0x14,new byte[]{0,16,0},length),Arrays.copyOf(payload,length)));
        check(Arrays.equals(cmd(0x14,new byte[]{0,16,1},4095),Arrays.copyOfRange(payload,1,4096)));
        send(0x14,0,new byte[]{0,16,1},4096,0x6B00);
        ByteArrayOutputStream metadata=new ByteArrayOutputStream();metadata.write(new byte[]{0,0});metadata.write(big);
        cmd(0x26,metadata.toByteArray(),0);cmd(0x23,sha(big),0);
        sim.reset();check(sim.selectApplet(a));check(Arrays.equals(cmd(0x14,new byte[]{0,16,0},4096),payload));check(Arrays.equals(cmd(0x11,new byte[]{0,0},big.length),big));
        send(0x25,0,upload.toByteArray(),0,0x6985);
        ((short[])available.get(applet))[0]=0;((short[])available.get(applet))[1]=2208;
        cmd(0x30,new byte[0],0);byte[] partial=cmd(0x10,new byte[0],93);check(((partial[5]&255)*256+(partial[6]&255))==52);
        cmd(0x30,new byte[0],0);check(Arrays.equals(cmd(0x10,new byte[0],93),partial));
        System.out.println("PASS: "+checks+" actual-applet APDU and persistence assertions");
    }
}
