#!/bin/bash
# balanceador de base de datos haproxy (capa 3)
# reparte las conexiones de wordpress entre los tres nodos del cluster galera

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


# actualizamos la lista de paquetes e instalamos haproxy y ufw (firewall)
echo "--> instalando haproxy en $(hostname)"
apt-get update
apt-get install -y haproxy ufw


# creamos la configuracion de haproxy (sustituimos la que trae, ya que la escribimos entera)-->
# global (log, usuario con el que se ejecuta y carpeta en la que se encierra) y defaults (valores comunes)
# en el bloque "galera"-->
# bind (solo escucha en su ip de la red interna, puerto 3306, como si fuera un mariadb),
# mode tcp (reenvia las conexiones tal cual, no entiende sql),
# balance roundrobin (cada conexion nueva va a un nodo, por turnos),
# option mysql-check (comprueba cada nodo iniciando sesion con el usuario de haproxy, post-41 es el protocolo
# de inicio de sesion de las versiones nuevas de mariadb, asi mariadb no lo cuenta como conexion fallida)
# e inter 2s fall 3 rise 2 (comprueba cada 2 segundos, con 3 fallos aparta el nodo y con 2 aciertos lo vuelve a meter)
cat > /etc/haproxy/haproxy.cfg <<EOF
global
    log /dev/log local0
    log /dev/log local1 notice
    chroot /var/lib/haproxy
    user haproxy
    group haproxy
    daemon

defaults
    log     global
    mode    tcp
    option  tcplog
    option  dontlognull
    timeout connect 5s
    timeout check   2s
    timeout client  30m
    timeout server  30m

listen galera
    bind $IP_PX:3306
    mode tcp
    balance roundrobin
    option mysql-check user $HAP_U post-41
    default-server inter 2s fall 3 rise 2
    server serverdatosfeli  $IP_D1:3306 check
    server serverdatos2feli $IP_D2:3306 check
    server serverdatos3feli $IP_D3:3306 check
EOF

# comprobamos que la configuracion es correcta y reiniciamos haproxy para que se guarden los cambios
haproxy -c -f /etc/haproxy/haproxy.cfg
systemctl enable haproxy
systemctl restart haproxy


# configuramos el firewall--> ssh solo desde el host de vagrant
# y el 3306 solo desde serverNFS, que es donde se ejecuta wordpress
ufw --force reset
ufw default deny incoming
ufw allow from $IP_VAGRANT to any port 22 proto tcp
ufw allow from $IP_NFS to any port 3306 proto tcp
ufw --force enable

echo "--> haproxy escuchando en $IP_PX:3306"
