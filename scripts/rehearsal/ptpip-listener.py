# Accepts on 15740 so the app's reconnect probe behaves as it would against a paired camera.
import socket
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", 15740)); s.listen(8)
while True:
    c, _ = s.accept(); c.close()
