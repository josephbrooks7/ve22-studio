#include <CoreMIDI/CoreMIDI.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stddef.h>
#include <stdio.h>
static MIDIClientRef client; static MIDIPortRef input,output; static MIDIEndpointRef source,dest;
static void (*sink)(const char *);
static int target(MIDIEndpointRef ep){ MIDIEntityRef e=0; MIDIDeviceRef d=0; CFStringRef n=NULL; if(MIDIEndpointGetEntity(ep,&e)||!e||MIDIEntityGetDevice(e,&d)||!d||MIDIObjectGetStringProperty(d,kMIDIPropertyName,&n)||!n)return 0; int ok=CFStringCompare(n,CFSTR("VE-22"),kCFCompareCaseInsensitive)==kCFCompareEqualTo; CFRelease(n);return ok; }
static void receive(const MIDIPacketList *list,void *a,void *b){const MIDIPacket *p=(const MIDIPacket *)((const unsigned char *)list+offsetof(MIDIPacketList,packet));for(UInt32 i=0;i<list->numPackets;i++){char buf[2048]="RX";size_t pos=2;const unsigned char *bytes=(const unsigned char *)p+offsetof(MIDIPacket,data);for(unsigned j=0;j<p->length && pos+4<sizeof buf;j++)pos+=snprintf(buf+pos,sizeof buf-pos," %02X",bytes[j]);if(sink)sink(buf);if(i+1<list->numPackets)p=MIDIPacketNext(p);}}
void ve_close(void){if(input&&source)MIDIPortDisconnectSource(input,source);if(input)MIDIPortDispose(input);if(output)MIDIPortDispose(output);if(client)MIDIClientDispose(client);input=output=client=source=dest=0;}
int ve_open(void (*cb)(const char *)){ve_close();sink=cb;unsigned ns=0,nd=0;for(ItemCount i=0;i<MIDIGetNumberOfSources();i++){MIDIEndpointRef x=MIDIGetSource(i);if(target(x)){source=x;ns++;}}for(ItemCount i=0;i<MIDIGetNumberOfDestinations();i++){MIDIEndpointRef x=MIDIGetDestination(i);if(target(x)){dest=x;nd++;}}if(ns!=1||nd!=1)return -1;OSStatus st;if((st=MIDIClientCreate(CFSTR("VE22 Studio"),NULL,NULL,&client))||(st=MIDIInputPortCreate(client,CFSTR("Input"),receive,NULL,&input))||(st=MIDIOutputPortCreate(client,CFSTR("Output"),&output))||(st=MIDIPortConnectSource(input,source,NULL))){ve_close();return st;}return 0;}
int ve_identity(void){if(!output||!dest)return -1;Byte msg[]={0xF0,0x7E,0x7F,0x06,0x01,0xF7};MIDIPacketList list;MIDIPacket *p=MIDIPacketListInit(&list);if(!MIDIPacketListAdd(&list,sizeof list,p,0,sizeof msg,msg))return -2;return MIDISend(output,dest,&list);}

int ve_endpoint_state(void) {
    MIDIEndpointRef foundSource = 0, foundDest = 0;
    unsigned sources = 0, destinations = 0;
    for (ItemCount i = 0; i < MIDIGetNumberOfSources(); i++) {
        MIDIEndpointRef endpoint = MIDIGetSource(i);
        if (target(endpoint)) { foundSource = endpoint; sources++; }
    }
    for (ItemCount i = 0; i < MIDIGetNumberOfDestinations(); i++) {
        MIDIEndpointRef endpoint = MIDIGetDestination(i);
        if (target(endpoint)) { foundDest = endpoint; destinations++; }
    }
    if (sources != 1 || destinations != 1) return 0;
    return input && output && source == foundSource && dest == foundDest ? 2 : 1;
}

/* Sends one Roland Data Request (RQ1). Refuses anything else, so the app
   cannot write to, reset or reconfigure the pedal through this function.
   Layout: F0 41 dev model(1-4) 11 addr(4) size(4) checksum F7 */
int ve_send_read(const unsigned char *bytes, int length) {
    if (!output || !dest) return -1;
    if (length < 15 || length > 18) return -3;
    if (bytes[0] != 0xF0 || bytes[1] != 0x41 || bytes[length - 1] != 0xF7) return -3;
    for (int i = 1; i < length - 1; i++) if (bytes[i] >= 0x80) return -3;
    int command = length - 11;
    if (bytes[command] != 0x11) return -3;
    int sum = 0;
    for (int i = command + 1; i < length - 2; i++) sum += bytes[i];
    if (((128 - sum % 128) % 128) != bytes[length - 2]) return -3;
    Byte buffer[256];
    MIDIPacketList *list = (MIDIPacketList *)buffer;
    MIDIPacket *p = MIDIPacketListInit(list);
    if (!MIDIPacketListAdd(list, sizeof buffer, p, 0, (ByteCount)length, bytes)) return -2;
    return MIDISend(output, dest, list);
}
