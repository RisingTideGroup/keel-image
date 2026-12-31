# Stands in for GHCR: acme/app is private (login me/pat), acme/pub is public. Writes each pushed tag's digest to a file in $1.
import http.server,json,base64,hashlib,sys
OK='Basic '+base64.b64encode(b'me:pat').decode()
M='application/vnd.oci.image.manifest.v1+json'
orig=json.dumps({'schemaVersion':2,'mediaType':M,'config':{'mediaType':'application/vnd.oci.image.config.v1+json','digest':'sha256:'+'0'*64,'size':2},'layers':[]}).encode()
tags={('acme/app','main'):orig,('acme/pub','main'):orig}
class H(http.server.BaseHTTPRequestHandler):
    protocol_version='HTTP/1.1'
    def handle_one_request(s):
        # Keel tries https first. Answer that like a real http server, so that it goes on with http.
        try: first=s.rfile.peek(1)[:1]
        except ConnectionError: first=b''
        if first==b'\x16':
            s.wfile.write(b'HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n'); s.close_connection=True
        else: super().handle_one_request()
    def out(s,c,b=b'',h={}):
        s.send_response(c)
        for k,v in h.items(): s.send_header(k,v)
        s.send_header('Content-Length',str(len(b))); s.end_headers()
        if s.command!='HEAD': s.wfile.write(b)
    def do_GET(s):
        body=s.rfile.read(int(s.headers.get('Content-Length') or 0))
        a=s.headers.get('Authorization'); p=s.path.split('?')[0]
        print(s.command,p,'auth' if a else 'anon',s.headers.get('Accept','')[:40],flush=True)
        if p=='/token':
            if a==OK: return s.out(200,b'{"token":"T"}',{'Content-Type':'application/json'})
            if a or 'acme/pub' not in s.path: return s.out(403)
            return s.out(200,b'{"token":"P"}',{'Content-Type':'application/json'})
        if a!='Bearer T' and not(a=='Bearer P' and '/acme/pub/' in p):
            return s.out(401,b'',{'WWW-Authenticate':'Bearer realm="http://127.0.0.1:5001/token",service="r",scope="repository:acme/app:pull"'})
        if p.endswith('/tags/list'): return s.out(200,b'{}')
        if '/blobs/' in p: return s.out(200,b'{"os":"linux","architecture":"amd64"}')
        if '/manifests/' in p:
            r,t=p[4:].split('/manifests/')
            if s.command=='PUT':
                json.loads(body); tags[(r,t)]=body
                d='sha256:'+hashlib.sha256(body).hexdigest(); open(sys.argv[1]+'/'+t,'w').write(d); print('PUT-OK',t,d,s.headers['Content-Type'],flush=True)
                return s.out(201,b'',{'Docker-Content-Digest':d})
            b=tags.get((r,t))
            if b is None: return s.out(404)
            return s.out(200,b,{'Content-Type':M,'Docker-Content-Digest':'sha256:'+hashlib.sha256(b).hexdigest()})
        s.out(200,b'{}')
    do_HEAD=do_PUT=do_GET
    def log_message(*a): pass
http.server.ThreadingHTTPServer(('127.0.0.1',5001),H).serve_forever()
