# Announces a Canon EOS camera's EOS Utility service from this Mac, the way an R5 in
# "Remote control (EOS Utility)" mode should, so the app's discovery has something real to hear.
import socket, sys, time
iface = sys.argv[1]; service = sys.argv[2] if len(sys.argv) > 2 else "urn:schemas-canon-com:service:ICPO-WFTEOSSystemService:1"
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(iface))
msg = ("NOTIFY * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nCACHE-CONTROL: max-age=1800\r\n"
       "LOCATION: http://%s:49152/upnp/CameraDevDesc.xml\r\nNT: %s\r\nNTS: ssdp:alive\r\n"
       "USN: uuid:00000000-0000-0000-0001-REHEARSAL::%s\r\n\r\n" % (iface, service, service)).encode()
while True:
    s.sendto(msg, ("239.255.255.250", 1900)); time.sleep(2)
