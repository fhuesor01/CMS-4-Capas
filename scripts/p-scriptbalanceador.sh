#!/bin/bash
# balanceador de carga nginx (capa 1), la unica maquina expuesta
# reparte las peticiones entre los dos servidores web

# cargamos las variables del .env quitandole antes los finales de linea de windows (\r)
# si no existe el .env (por ejemplo nada mas clonar el repo) usamos el .env.example
ENV_F=/vagrant/scripts/.env
[ -f "$ENV_F" ] || ENV_F=/vagrant/scripts/.env.example
# set -a hace que todas las variables que cargamos se exporten solas
set -a
source <(sed 's/\r$//' "$ENV_F")
# desactivamos la importacion de variables
set +a

# set -e hace que el script se pare en el primer error
set -e

# con esta linea hacemos que apt no se pare a preguntarnos nada durante la instalacion
export DEBIAN_FRONTEND=noninteractive


# actualizamos la lista de paquetes e instalamos nginx, curl (para comprobar el reparto) y ufw (firewall)
echo "--> instalando nginx en $(hostname)"
apt-get update
apt-get install -y nginx curl ufw


# creamos un formato de log propio en conf.d, para ver a que servidor web se ha mandado cada peticion-->
# ip del visitante, hora, peticion y codigo de respuesta,
# upstream_addr (ip y puerto del servidor web elegido) y upstream_http_x_servidor (el nombre que nos devuelve
# en su cabecera X-Servidor)
# y el tamaño maximo de subida (por defecto nginx solo deja 1 MB y daria el error "413 Request Entity Too Large")
cat > /etc/nginx/conf.d/balanceo.conf <<EOF
log_format balanceo '\$remote_addr [\$time_local] "\$request" \$status '
                    'servidor=\$upstream_addr (\$upstream_http_x_servidor)';

client_max_body_size $SUBIDA;
EOF

# creamos el sitio del balanceador-->
# upstream (grupo con los dos servidores web, por defecto reparte por turnos, round robin,
# max_fails y fail_timeout hacen que con 3 fallos un servidor se aparte durante 10 segundos)
# access_log (el log de solicitudes)
# proxy_pass (manda la peticion al grupo de servidores web)
# proxy_set_header-->
#   Host con $http_host (el nombre con el puerto, localhost:8080, con $host se perderia el puerto)
#   X-Real-IP y X-Forwarded-For (ip del visitante, para que los servidores web la pongan en sus logs)
#   X-Forwarded-Proto (protocolo con el que ha entrado el visitante)
# proxy_connect_timeout (si un servidor web no contesta en 2 segundos lo da por caido)
# y proxy_next_upstream (si un servidor web falla, la misma peticion se manda al otro, asi el cliente no ve el error)
cat > /etc/nginx/sites-available/balanceador <<EOF
upstream servidoresweb {
    server $IP_W1:80 max_fails=3 fail_timeout=10s;
    server $IP_W2:80 max_fails=3 fail_timeout=10s;
}

server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;

    access_log /var/log/nginx/access.log balanceo;

    location / {
        proxy_pass http://servidoresweb;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_connect_timeout 2s;
        proxy_next_upstream error timeout http_502 http_503 http_504;
    }
}
EOF

# activamos nuestro sitio y desactivamos el de por defecto
ln -sf /etc/nginx/sites-available/balanceador /etc/nginx/sites-enabled/balanceador
rm -f /etc/nginx/sites-enabled/default

# pasamos un test de la configuracion y reiniciamos nginx para que se guarden los cambios
nginx -t
systemctl restart nginx


# configuramos el firewall--> ssh solo desde el host de vagrant y el 80 desde cualquier origen
# (desde fuera solo se llega por el puerto 8080 que redirige vagrant)
ufw --force reset
ufw default deny incoming
ufw allow from $IP_VAGRANT to any port 22 proto tcp
ufw allow 80/tcp
ufw --force enable


# para acabar hacemos cuatro peticiones seguidas para ver que responden los dos servidores web
# (con la cabecera Host le pasamos la direccion del sitio sin el http://, localhost:8080, como hace el navegador)
for i in 1 2 3 4; do
    curl -sI -H "Host: ${WP_URL#http://}" http://127.0.0.1/ | grep "^X-Servidor" || true
done
echo "--> wordpress disponible en $WP_URL"
