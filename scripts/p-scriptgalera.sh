#!/bin/bash
# nodo del cluster mariadb galera (capa 4)
# el mismo script sirve para los tres nodos, el vagrantfile le pasa-->
# NODO (numero de nodo 1, 2 o 3), IP_NODO (su ip) y las ips de toda la red

# cargamos las variables del .env quitandole antes los finales de linea de windows (\r)
# si no existe el .env (por ejemplo nada mas clonar el repo) usamos el .env.example
ENV_F=/vagrant/scripts/.env
[ -f "$ENV_F" ] || ENV_F=/vagrant/scripts/.env.example
# set -a hace que todas las variables que cargamos se exporten solas
set -a
source <(sed 's/\r$//' "$ENV_F")
# desactivamos la importacion de variables
set +a

# set -e hace que el script se pare en el primer error para no dejar el nodo a medias
set -e

# con esta linea hacemos que apt no se pare a preguntarnos nada durante la instalacion
export DEBIAN_FRONTEND=noninteractive


# sacamos las ips de los otros dos nodos (las necesitamos para el firewall y para saber si hay cluster)
OTROS=""
for IP in $IP_D1 $IP_D2 $IP_D3; do
    [ "$IP" = "$IP_NODO" ] || OTROS="$OTROS $IP"
done

# funciones para preguntarle a mariadb por el estado-->
# estado_cluster (Primary si el nodo forma parte de un cluster que funciona)
# y estado_nodo (Synced cuando el nodo tiene todos los datos al dia)
estado_cluster() {
    mysql -N -e "SHOW STATUS LIKE 'wsrep_cluster_status'" 2>/dev/null | awk '{print $2}'
}
estado_nodo() {
    mysql -N -e "SHOW STATUS LIKE 'wsrep_local_state_comment'" 2>/dev/null | awk '{print $2}'
}

# devuelve correcto si alguno de los otros nodos tiene galera en marcha (puerto 4567)
# asi sabemos si hay un cluster al que unirse o si hay que crearlo
hay_otro_nodo() {
    for IP in $OTROS; do
        if timeout 2 bash -c "</dev/tcp/$IP/4567" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}


# actualizamos la lista de paquetes e instalamos los necesarios-->
# mariadb-server (servidor de bd), galera-4 (la libreria que sincroniza los nodos),
# rsync (con el que un nodo nuevo recibe la copia completa de los datos) y ufw (firewall)
echo "--> instalando mariadb y galera en $(hostname)"
apt-get update
apt-get install -y mariadb-server galera-4 rsync ufw


# configuramos el firewall antes de arrancar galera-->
# ssh solo desde el host de vagrant
# 3306 (mariadb) solo desde haproxy y desde serverNFS (desde serverNFS es para poder demostrar que el usuario
# de wordpress tiene el acceso denegado si se conecta directamente, si no lo abrimos saldria un timeout)
# y los puertos de galera solo desde los otros dos nodos-->
# 4567 tcp/udp (replicacion), 4568 (IST, copia de los cambios que le faltan a un nodo)
# y 4444 (SST, copia completa de los datos con rsync)
ufw --force reset
ufw default deny incoming
ufw allow from $IP_VAGRANT to any port 22 proto tcp
ufw allow from $IP_PX to any port 3306 proto tcp
ufw allow from $IP_NFS to any port 3306 proto tcp
for IP in $OTROS; do
    ufw allow from $IP to any port 4567 proto tcp
    ufw allow from $IP to any port 4567 proto udp
    ufw allow from $IP to any port 4568 proto tcp
    ufw allow from $IP to any port 4444 proto tcp
done
ufw --force enable


# creamos la configuracion de galera en un fichero propio (60-galera.cnf se lee despues del 50-server.cnf,
# asi su bind-address sustituye al 127.0.0.1 que trae por defecto)-->
# bind-address (el nodo solo escucha en la red interna),
# binlog_format, default_storage_engine e innodb_autoinc_lock_mode (requisitos de galera, registro por filas,
# tablas innodb y autoincremento intercalado para que dos nodos no den el mismo id),
# wsrep_on y wsrep_provider (activamos galera y le decimos donde esta su libreria),
# wsrep_cluster_name (nombre del cluster, igual en los tres), wsrep_cluster_address (los tres nodos),
# wsrep_node_address y wsrep_node_name (ip y nombre de este nodo) y wsrep_sst_method (la copia completa se hace con rsync)
# lo generamos en una variable para compararlo con el que ya hay y saber si ha cambiado
CONF=/etc/mysql/mariadb.conf.d/60-galera.cnf
NUEVA=$(cat <<EOF
[mysqld]
bind-address = $IP_NODO
binlog_format = ROW
default_storage_engine = InnoDB
innodb_autoinc_lock_mode = 2

[galera]
wsrep_on = ON
wsrep_provider = /usr/lib/galera/libgalera_smm.so
wsrep_cluster_name = "$CLUSTER"
wsrep_cluster_address = "gcomm://$IP_D1,$IP_D2,$IP_D3"
wsrep_node_address = $IP_NODO
wsrep_node_name = $(hostname)
wsrep_sst_method = rsync
EOF
)

CAMBIO=0
if [ ! -f "$CONF" ] || [ "$(cat $CONF)" != "$NUEVA" ]; then
    echo "$NUEVA" > $CONF
    CAMBIO=1
fi


# arrancamos el nodo, dependiendo de como este el cluster-->
# si ya esta en el cluster y la configuracion no ha cambiado no hacemos nada (asi el script se puede volver a lanzar)
# si hay otro nodo en marcha reiniciamos mariadb y se une solo al cluster (recibe los datos por rsync)
# si no hay ningun nodo en marcha y es el nodo 1, creamos el cluster con galera_new_cluster
# y si no hay ninguno y no es el nodo 1, paramos, ya que no tiene a quien unirse
if [ "$(estado_cluster)" = "Primary" ] && [ "$CAMBIO" = "0" ]; then
    echo "--> el nodo ya forma parte del cluster y su configuracion no ha cambiado"
elif hay_otro_nodo; then
    echo "--> uniendo $(hostname) al cluster"
    systemctl restart mariadb
elif [ "$NODO" = "1" ]; then
    echo "--> no hay ningun nodo en marcha, creando el cluster en $(hostname)"
    systemctl stop mariadb
    galera_new_cluster
else
    echo "ERROR--> no hay ningun nodo del cluster en marcha al que unirse"
    exit 1
fi

# mariadb arranca solo al encender la maquina, asi el nodo se vuelve a unir al cluster si se reinicia
systemctl enable mariadb

# esperamos hasta un minuto a que el nodo tenga todos los datos (Synced)
for i in $(seq 1 30); do
    [ "$(estado_nodo)" = "Synced" ] && break
    sleep 2
done


# creamos la bd y los usuarios solo en el nodo 1, galera los copia solo a los otros dos-->
# la bd (utf8mb4 que es la que usa wordpress)
# el usuario de wordpress, que solo puede conectarse desde la ip de haproxy, con permisos solo sobre su bd
# (el ALTER USER es para que si cambiamos la contraseña en el .env se actualice al relanzar el script)
# y el usuario de haproxy, sin contraseña ni permisos, que solo sirve para comprobar que el nodo responde
if [ "$NODO" = "1" ]; then
mysql <<EOF
CREATE DATABASE IF NOT EXISTS $DB_N CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '$DB_U'@'$IP_PX' IDENTIFIED BY '$DB_P';
ALTER USER '$DB_U'@'$IP_PX' IDENTIFIED BY '$DB_P';
GRANT ALL PRIVILEGES ON $DB_N.* TO '$DB_U'@'$IP_PX';
CREATE USER IF NOT EXISTS '$HAP_U'@'$IP_PX';
FLUSH PRIVILEGES;
EOF
fi


# para acabar mostramos el estado del cluster visto desde este nodo-->
# wsrep_cluster_size (numero de nodos), wsrep_cluster_status (Primary) y wsrep_local_state_comment (Synced)
mysql -e "SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_size','wsrep_cluster_status','wsrep_local_state_comment');"
