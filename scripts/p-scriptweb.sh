#!/bin/bash
# servidor web nginx (capa 2), el mismo script sirve para los dos servidores web
# montan la carpeta de wordpress por nfs y le mandan el codigo php a php-fpm, en serverNFS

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


# actualizamos la lista de paquetes e instalamos los necesarios-->
# nginx (servidor web), nfs-common (cliente nfs), curl (para comprobar que responde) y ufw (firewall)
echo "--> instalando nginx y el cliente nfs en $(hostname)"
apt-get update
apt-get install -y nginx nfs-common curl ufw


# montamos la carpeta de wordpress por nfs, en la misma ruta que tiene en serverNFS
# (tiene que ser la misma, ya que nginx le manda a php-fpm la ruta del fichero php tal como la ve el)
# lo añadimos al fstab para que se monte solo al arrancar-->
# ro (solo lectura, igual que la exporta serverNFS), nfsvers=4.2 (nfs version 4, solo necesita el puerto 2049)
# y _netdev (espera a que haya red antes de montarlo)
# antes borramos la linea si ya estaba, para no duplicarla al relanzar el script
mkdir -p $DIR_WP
sed -i "\|[[:space:]]$DIR_WP[[:space:]]|d" /etc/fstab
echo "$IP_NFS:$DIR_WP $DIR_WP nfs ro,nfsvers=4.2,_netdev 0 0" >> /etc/fstab
systemctl daemon-reload
# si no esta montada la montamos ya
mountpoint -q $DIR_WP || mount $DIR_WP

# hacemos que nginx no arranque hasta que la carpeta de wordpress este montada,
# asi al encender la maquina nunca sirve una carpeta vacia
mkdir -p /etc/systemd/system/nginx.service.d
cat > /etc/systemd/system/nginx.service.d/nfs.conf <<EOF
[Unit]
RequiresMountsFor=$DIR_WP
EOF
systemctl daemon-reload


# tamaño maximo de subida en nginx, lo ponemos en conf.d para que se aplique a todos los sitios
# (por defecto nginx solo deja 1 MB y daria el error "413 Request Entity Too Large")
cat > /etc/nginx/conf.d/subidas.conf <<EOF
client_max_body_size $SUBIDA;
EOF

# creamos el sitio de wordpress (puerto 80)-->
# root (carpeta de wordpress montada por nfs), index (primero busca index.php),
# set_real_ip_from y real_ip_header (si la peticion viene del balanceador, cogemos la ip del visitante de su
# cabecera X-Forwarded-For, asi en los logs sale la ip del visitante y no la del balanceador),
# add_header X-Servidor (cabecera con el nombre de este servidor en todas las respuestas, always hace que
# vaya tambien en las redirecciones y errores; escribimos el nombre que da hostname y no la variable de nginx,
# para que salga tal cual, con las mayusculas),
# absolute_redirect off (las redirecciones que hace nginx, por ejemplo de /wp-admin a /wp-admin/, son relativas,
# si no nginx pondria su puerto 80 y se perderia el 8080 del balanceador),
# try_files (si no existe el fichero o la carpeta pedida se lo pasa a index.php, asi funcionan los enlaces permanentes),
# los .php se los pasamos a php-fpm en serverNFS por su socket tcp
# y no dejamos acceder a los ficheros ocultos (.htaccess, .git...)
cat > /etc/nginx/sites-available/wordpress <<EOF
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;

    root $DIR_WP;
    index index.php index.html;

    set_real_ip_from $IP_LB;
    real_ip_header X-Forwarded-For;

    add_header X-Servidor "$(hostname)" always;

    absolute_redirect off;

    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    location ~ \.php\$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass $IP_NFS:9000;
    }

    location ~ /\. {
        deny all;
    }
}
EOF

# activamos nuestro sitio y desactivamos el de por defecto
ln -sf /etc/nginx/sites-available/wordpress /etc/nginx/sites-enabled/wordpress
rm -f /etc/nginx/sites-enabled/default

# pasamos un test de la configuracion y reiniciamos nginx para que se guarden los cambios
nginx -t
systemctl restart nginx


# configuramos el firewall--> ssh solo desde el host de vagrant
# y el 80 solo desde el balanceador, que es el unico que puede pedirnos paginas
ufw --force reset
ufw default deny incoming
ufw allow from $IP_VAGRANT to any port 22 proto tcp
ufw allow from $IP_LB to any port 80 proto tcp
ufw --force enable


# para acabar comprobamos el montaje y que el servidor responde con su cabecera
df -h $DIR_WP
curl -sI http://127.0.0.1/ | grep -E "^HTTP|^X-Servidor" || echo "AVISO--> el servidor web no responde"
