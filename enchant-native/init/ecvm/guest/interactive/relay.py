"""Forward host-only vsock connections to guest loopback."""
import socket, select, threading, contextlib
def relay(client):
    with client, contextlib.suppress(OSError):
        client.settimeout(10)
        port = int.from_bytes(client.recv(2,socket.MSG_WAITALL),'big')
        with socket.create_connection(('127.0.0.1',port),timeout=5) as backend:
            client.sendall(b'+')
            while True:
                ready,_,_ = select.select([client,backend],[],[],90)
                if not ready: return
                for src in ready:
                    data=src.recv(65536)
                    if not data: return
                    (backend if src is client else client).sendall(data)
s=socket.socket(socket.AF_VSOCK)
s.bind((socket.VMADDR_CID_ANY,5000))
s.listen(32)
open("/run/relay-ready","w").close()
while True:
    c,peer=s.accept()
    if peer[0]==2: threading.Thread(target=relay,args=(c,),daemon=True).start()
    else: c.close()
