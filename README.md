# CMS 4 Capas

# Índice

- Introducción y arquitectura
    - Máquinas
    - Seguridad
    - Estructura de archivos
    - Diferencias con el enunciado
    - Despliegue
- Vagrantfile
- Aprovisionamiento Galera
- Aprovisionamiento HAProxy
- Aprovisionamiento NFS y PHP-FPM
- Aprovisionamiento servidores web
- Aprovisionamiento balanceador
- Comprobaciones
    - Infraestructura
    - Clúster
    - HAProxy
    - Servidor NFS
    - Servidores web
    - Balanceador
    - WordPress
- Volver a arrancar el clúster Galera
- Incidencias
- Bibliografía
- Screencast

---

# Introducción y arquitectura

---

En esta práctica desplegamos el CMS WordPress en una infraestructura en alta disponibilidad de cuatro capas basada en una pila LEMP, automatizando todo el proceso mediante scripts de bash, de forma que con un solo `vagrant up` las ocho máquinas quedan creadas, configuradas y funcionando sin hacer nada a mano. Al igual que en las prácticas anteriores, todas las máquinas son Debian 12 creadas con Vagrant (con VirtualBox como proveedor), pero esta vez repartimos cada servicio en su propia máquina y duplicamos las partes importantes, de forma que si cae un servidor web o un nodo de la base de datos, WordPress sigue funcionando.

- **L**inux: Debian 12 (Bookworm), con el box `debian/bookworm64` en las ocho máquinas.
- **E** (Nginx): balanceador de carga en la capa 1 y servidor web en los dos servidores de la capa 2.
- **M**ariaDB: clúster MariaDB Galera de tres nodos sincronizados, en la capa 4.
- **P**HP-FPM: procesa el PHP que le mandan los servidores web por un socket TCP, en la misma máquina que el servidor NFS.
- **NFS**: comparte la carpeta de WordPress, que solo está en el servidor NFS, con los dos servidores web.
- **HAProxy**: balanceador de la base de datos en la capa 3, que reparte las conexiones de WordPress entre los tres nodos del clúster y deja de mandarlas al nodo que cae.
- **WordPress**: instalado y configurado por completo con WP-CLI, sin pasar por el asistente del navegador, y preparado para trabajar detrás de un balanceador.

## Máquinas

| Capa | Máquina | Función | IP (red interna) | Puertos (anfitrión → máquina) | RAM / CPU |
| --- | --- | --- | --- | --- | --- |
| 1 | balanceadorfeli | Balanceador de carga Nginx | 192.168.20.10 | 8080 → 80 | 512 MB / 1 |
| 2 | serverweb1feli | Servidor web Nginx | 192.168.20.11 | Ninguno | 512 MB / 1 |
| 2 | serverweb2feli | Servidor web Nginx | 192.168.20.12 | Ninguno | 512 MB / 1 |
| 2 | serverNFSfeli | Servidor NFS + PHP-FPM + WordPress | 192.168.20.20 | Ninguno | 512 MB / 1 |
| 3 | proxyBBDDfeli | Balanceador de BD HAProxy | 192.168.20.30 | Ninguno | 512 MB / 1 |
| 4 | serverdatosfeli | Nodo 1 del clúster Galera | 192.168.20.41 | Ninguno | 1 GB / 1 |
| 4 | serverdatos2feli | Nodo 2 del clúster Galera | 192.168.20.42 | Ninguno | 1 GB / 1 |
| 4 | serverdatos3feli | Nodo 3 del clúster Galera | 192.168.20.43 | Ninguno | 1 GB / 1 |

```
                         Navegador del anfitrión
                          http://localhost:8080
                                    │ (8080 → 80)
                                    ▼
 CAPA 1   ┌──────────────────────────────────────────────────┐
          │      balanceadorfeli (192.168.20.10) - Nginx     │
          └──────────────────────────────────────────────────┘
                    │ HTTP (80), por turnos   │
                    ▼                         ▼
 CAPA 2   ┌───────────────────────┐ ┌───────────────────────┐
          │ serverweb1feli (.11)  │ │ serverweb2feli (.12)  │
          │        Nginx          │ │        Nginx          │
          └───────────────────────┘ └───────────────────────┘
                │ NFS (2049) y PHP (9000) │
                ▼                         ▼
          ┌──────────────────────────────────────────────────┐
          │           serverNFSfeli (192.168.20.20)          │
          │           NFS + PHP-FPM + WordPress              │
          └──────────────────────────────────────────────────┘
                                    │ MariaDB (3306)
                                    ▼
 CAPA 3   ┌──────────────────────────────────────────────────┐
          │      proxyBBDDfeli (192.168.20.30) - HAProxy     │
          └──────────────────────────────────────────────────┘
                 │ 3306, por turnos y comprobando cada nodo
                 ▼                  ▼                  ▼
 CAPA 4   ┌──────────────┐   ┌──────────────┐   ┌──────────────┐
          │ serverdatos  │   │ serverdatos2 │   │ serverdatos3 │
          │  feli (.41)  │   │  feli (.42)  │   │  feli (.43)  │
          └──────────────┘   └──────────────┘   └──────────────┘
                 └──────────────────┴──────────────────┘
                     replicación Galera (4567, 4568 y 4444)

 Todas las máquinas tienen además el adaptador NAT de Vagrant (SSH y salida a Internet)
```

- Todas las máquinas están en una red interna de VirtualBox (redfeli, `192.168.20.0/24`), creada con la opción `virtualbox__intnet` del vagrantfile. A diferencia de una red privada normal, la máquina anfitriona no tiene ninguna interfaz en esta red, por lo que no puede llegar a ninguna de las máquinas por su IP.
- La única forma de llegar desde el anfitrión a la aplicación es el puerto 8080, que Vagrant redirige al puerto 80 del balanceador. El resto de máquinas no tienen ningún puerto reenviado (aparte del SSH que usa Vagrant para administrarlas).
- WordPress solo está en serverNFSfeli, los servidores web montan su carpeta por NFS y le mandan el código PHP a PHP-FPM, que está en esa misma máquina, por un socket TCP.
- WordPress nunca se conecta directamente a un nodo del clúster, sino a HAProxy, que reparte las conexiones entre los tres nodos. El usuario de la BD (`wp_user`) solo existe para la IP de HAProxy, por lo que si intenta conectarse directamente a un nodo, MariaDB le deniega el acceso.
- Cada máquina mantiene el adaptador NAT que añade Vagrant, que usa para conectarse por SSH y que les da salida a Internet para descargar los paquetes, WP-CLI, WordPress y el tema. Por eso en el firewall de todas permitimos el puerto 22 solo desde `10.0.2.2` (la IP desde la que llega Vagrant).
- La infraestructura completa necesita unos 6 GB de RAM libres en el anfitrión (512 MB para cada máquina y 1 GB para cada nodo del clúster). En nuestro caso hemos mantenido 1 GB en los nodos.

## Seguridad

Cada máquina tiene su propio firewall con `ufw`, que deniega todo el tráfico entrante por defecto y solo permite lo necesario para su papel (en todas, el SSH solo desde `10.0.2.2`)—>

| Máquina | Puerto | Origen permitido |
| --- | --- | --- |
| balanceadorfeli | 80 (HTTP) | Cualquiera |
| serverweb1feli y serverweb2feli | 80 (HTTP) | Solo el balanceador (192.168.20.10) |
| serverNFSfeli | 2049 (NFS) y 9000 (PHP-FPM) | Solo los dos servidores web (192.168.20.11 y .12) |
| proxyBBDDfeli | 3306 (MariaDB) | Solo serverNFSfeli (192.168.20.20) |
| serverdatos(2/3)feli | 3306 (MariaDB) | Solo HAProxy (192.168.20.30) y serverNFSfeli (192.168.20.20) |
| serverdatos(2/3)feli | 4567 (TCP/UDP), 4568 y 4444 (Galera) | Solo los otros dos nodos del clúster |

Además del firewall, cada servicio tiene sus propias restricciones—>

- **Clúster:** cada nodo solo escucha en su IP de la red interna, y los usuarios de la BD (el de WordPress y el que usa HAProxy para comprobar los nodos) solo pueden conectarse desde la IP de HAProxy. El 3306 lo abrimos también a serverNFSfeli para poder demostrar que el usuario de WordPress tiene el acceso denegado si se conecta directamente a un nodo.
- **NFS:** la carpeta de WordPress solo se exporta a los dos servidores web, en solo lectura (`ro`) y con `root_squash`, por lo que el usuario root de un servidor web es tratado como un usuario sin permisos. Los servidores web no necesitan escribir nada, ya que quien escribe (por ejemplo al subir una imagen) es PHP-FPM en la propia serverNFSfeli.
- **PHP-FPM:** además del firewall, solo acepta peticiones de los dos servidores web (`listen.allowed_clients`).
- **Servidores web:** solo se fían de la cabecera con la IP del visitante (`X-Forwarded-For`) si la petición viene del balanceador, y no permiten acceder a los ficheros ocultos.
- **WordPress:** el usuario administrador no se llama `admin`, las tablas usan el prefijo `feli_` en vez del de por defecto (`wp_`), WP-CLI se ejecuta siempre como el usuario de PHP-FPM (`www-data`) y no como root, y los permisos son 755 en las carpetas, 644 en los ficheros y 640 en el `wp-config.php`.

## Estructura de archivos

```
.
├── Vagrantfile
└── scripts/
    ├── .env.example
    ├── p-scriptgalera.sh
    ├── p-scripthaproxy.sh
    ├── p-scriptnfs.sh
    ├── p-scriptweb.sh
    └── p-scriptbalanceador.sh
```

- `Vagrantfile`: define las ocho máquinas (box, nombres, red interna, IPs, puerto reenviado, recursos y scripts de aprovisionamiento) y les pasa a todos los scripts las IPs como variables de entorno.
- `scripts/.env.example`: el resto de variables que usan los scripts (nombre del clúster, BD, usuarios, sitio y administrador), con valores de ejemplo.
- `scripts/p-scriptgalera.sh`: nodo del clúster MariaDB Galera (el mismo script para los tres nodos), firewall, creación o unión al clúster y creación de la BD y los usuarios.
- `scripts/p-scripthaproxy.sh`: HAProxy repartiendo las conexiones entre los tres nodos y comprobando su estado, y firewall.
- `scripts/p-scriptnfs.sh`: servidor NFS, PHP-FPM por TCP, instalación y configuración de WordPress con WP-CLI, tareas programadas de WordPress, exportación NFS y firewall.
- `scripts/p-scriptweb.sh`: servidor web Nginx (el mismo script para los dos), montaje de WordPress por NFS, sitio con la cabecera del hostname y la IP real del visitante, y firewall.
- `scripts/p-scriptbalanceador.sh`: balanceador de carga Nginx con su log propio y firewall.

> Las credenciales del `.env.example` son de ejemplo para un entorno local. El `.env` con las contraseñas reales nunca se sube al repositorio, y si no existe, los scripts usan el `.env.example` para que el despliegue funcione nada más clonar.
> 

## Diferencias con el enunciado

| Enunciado | Nuestra práctica |
| --- | --- |
| Variables en un fichero `.env` | El `.env` está en `scripts/.env`, y si no existe, los scripts usan `scripts/.env.example`. Las IPs están en el vagrantfile, que las necesita para crear las máquinas, y este se las pasa a los scripts, así solo están escritas en un sitio |
| Un script por papel | Cinco scripts, la instalación de WordPress va dentro del script del servidor NFS, ya que WordPress solo está en esa máquina |
| Exportar WordPress por NFS con `root_squash` | Además de `root_squash`, lo exportamos en solo lectura (`ro`), ya que los servidores web no necesitan escribir |
| Tareas programadas de WordPress (no lo indica) | Las desactivamos en WordPress (`DISABLE_WP_CRON`) y las lanza `cron` en serverNFSfeli cada 5 minutos, ya que desde esa máquina WordPress no llega a su propia dirección (la del balanceador) |
| Los servidores web montan WordPress por NFS al arrancar | Además, Nginx no arranca hasta que la carpeta está montada, para no servir nunca una carpeta vacía |

## Despliegue

Si queremos usar nuestras propias contraseñas, copiamos el `.env.example` como `.env` y las cambiamos (si no, se usan las de ejemplo), y lanzamos el `vagrant up`—>

```powershell
copy scripts\.env.example scripts\.env
vagrant up
```

El `vagrant up` crea y aprovisiona las máquinas una detrás de otra, en el orden en que están en el vagrantfile, para que cada una encuentre lo que necesita, primero los tres nodos del clúster, después HAProxy, el servidor NFS, los dos servidores web y por último el balanceador. Si algún aprovisionamiento falla, podemos volver a lanzarlo en su máquina sin destruirla, ya que los scripts se pueden ejecutar varias veces sin duplicar configuración—>

```powershell
vagrant provision serverNFSfeli
```

Una vez acabado, WordPress está disponible en http://localhost:8080.

---

# Vagrantfile

---

Empezamos este Vagrantfile como con el resto, definiendo todas las variables que necesitamos para la creación de las distintas maquinas y sus aprovisionamientos (el resto de variables están en scripts/.env)—>

![imagen.png](img/imagen.png)

Con estas variables ya definidas pasamos a la configuración de la máquina, esta usará el box oficial de Debian 12 (Bookworm)—>

![imagen.png](img/imagen%201.png)

Las primeras maquinas que vamos a estar creando van a ser el cluster de tres nodos, como estas son pragmáticamente iguales y solo cambia su nombre ip y numero de nodo, creamos las 3 utilizando un bucle “for”—>

![imagen.png](img/imagen%202.png)

Seguimos con la capa 3, balanceador de BBDD HAProxy y su aprovisionamiento—>

![imagen.png](img/imagen%203.png)

Pasamos a la capa 2 donde empezamos creando el servidor NFS—>

![imagen.png](img/imagen%204.png)

Y siguiendo en la capa 2, creamos los 2 servidores web usando el mismo método “for” que para los nodos del cluster—>

![imagen.png](img/imagen%205.png)

Y por ultimo, la primera capa el balanceador—>

![imagen.png](img/imagen%206.png)

---

---

# Aprovisionamiento Galera

---

En nuestro script de aprovisionamiento de los nodos del clúster, el cual estará dentro de la carpeta “scripts”, como bien podemos ver en la ruta que especificamos en el vagrantfile, y que es el mismo para los tres nodos (el vagrantfile le pasa a cada uno su número de nodo y su IP), empezaremos cargando las variables del archivo “.env” (y si este no existe, las del “.env.example”), seguido de sacar las IPs de los otros dos nodos y de definir tres funciones, dos para preguntarle a MariaDB por el estado del clúster y del nodo, y otra para saber si alguno de los otros nodos tiene Galera en marcha, con esto ya actualizamos la lista de paquetes y descargamos los paquetes necesarios (MariaDB, Galera, rsync y ufw), a continuación configuramos el firewall antes de arrancar Galera, permitiendo el SSH solo desde nuestra IP de vagrant, el puerto de MariaDB solo desde HAProxy y desde el servidor NFS, y los puertos de Galera solo desde los otros dos nodos, seguimos creando la configuración de Galera en un fichero propio (“60-galera.cnf”), en la que el nodo solo escucha en la red interna, comparándola con la que ya hay para saber si ha cambiado, con la configuración ya creada arrancamos el nodo dependiendo de cómo esté el clúster (si ya forma parte de él no hace nada, si hay otro nodo en marcha se une a él, y si no hay ninguno y es el nodo 1, crea el clúster), esperando hasta un minuto a que tenga todos los datos sincronizados, seguimos creando solo en el nodo 1 la BD y los usuarios de WordPress y de HAProxy (los cuales solo pueden conectarse desde la IP de HAProxy), ya que Galera los copia solo al resto de nodos, para acabar mostrando el estado del clúster visto desde ese nodo—>

```bash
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
```

---

# Aprovisionamiento HAProxy

---

En nuestro script de aprovisionamiento de HAProxy, el cual estará dentro de la carpeta “scripts”, como bien podemos ver en la ruta que especificamos en el vagrantfile, empezaremos cargando las variables del archivo “.env”, seguido de actualizar la lista de paquetes y descargar HAProxy y ufw, con los paquetes ya descargados creamos la configuración entera de HAProxy, en la que escucha solo en su IP de la red interna por el puerto 3306 (como si fuera MariaDB), reenvía las conexiones tal cual (modo TCP) repartiéndolas por turnos entre los tres nodos del clúster, y comprueba cada 2 segundos que cada nodo responde iniciando sesión en él con el usuario de HAProxy, apartando el nodo que falla 3 veces y volviéndolo a meter cuando acierta 2, seguimos comprobando que la configuración es correcta y reiniciando HAProxy, para acabar configurando el firewall, en el cual solo estaremos permitiendo la conexión por ssh desde nuestra IP de vagrant y el puerto 3306 solo desde el servidor NFS, que es donde se ejecuta WordPress—>

```bash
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
```

---

# Aprovisionamiento NFS y PHP-FPM

---

En nuestro script de aprovisionamiento del servidor NFS y PHP-FPM, el cual estará dentro de la carpeta “scripts”, como bien podemos ver en la ruta que especificamos en el vagrantfile, empezaremos cargando las variables del archivo “.env”, seguido de arreglar la lentitud del DNS en la red NAT de VirtualBox para que WP-CLI no se corte al descargar, con esto ya actualizamos la lista de paquetes y descargamos los paquetes necesarios (el servidor NFS, PHP-FPM con las extensiones que necesita WordPress, el cliente de MariaDB, cron...), con los paquetes ya descargados ajustamos las directivas de PHP en un fichero propio (“99-wordpress.ini”) para no tocar el “php.ini” original, y cambiamos PHP-FPM para que escuche por un socket TCP en la red interna y solo acepte peticiones de los dos servidores web, seguimos descargando WP-CLI y esperando a que la BD responda a través de HAProxy, ya que sin ella no se puede instalar WordPress, a continuación, ejecutando WP-CLI siempre como el usuario de PHP-FPM (www-data) y no como root, descargamos WordPress en español (y si el paquete en español todavía no está publicado, en inglés) y creamos el “wp-config.php” con los datos de la BD, conectado a través de HAProxy, con el prefijo de tablas “feli_” y preparado para trabajar detrás de un balanceador, le ponemos como dirección del sitio la del balanceador y desactivamos sus tareas programadas, y lo instalamos sin pasar por el asistente del navegador, con un administrador que no se llama admin, con WordPress ya instalado activamos el idioma español, el título con nuestro nombre y la zona horaria de Madrid, ponemos los enlaces permanentes con el nombre de la entrada, instalamos y activamos el tema Astra, y creamos una página y una entrada propias (solo la primera vez que se instala para no duplicarlas), seguimos dejando como propietario de los archivos al usuario www-data, con permisos 755 en las carpetas, 644 en los ficheros y 640 en el “wp-config.php”, y programamos con cron las tareas de WordPress cada 5 minutos, a continuación exportamos la carpeta de WordPress por NFS solo a los dos servidores web, en solo lectura y con root_squash, para acabar configurando el firewall, en el cual solo estaremos permitiendo la conexión por ssh desde nuestra IP de vagrant y los puertos de NFS y PHP-FPM solo desde los dos servidores web—>

```bash
#!/bin/bash
# servidor nfs y motor php-fpm (capa 2)
# wordpress solo esta en esta maquina--> se exporta por nfs a los dos servidores web
# y php-fpm ejecuta su codigo php cuando se lo piden los servidores web por un socket tcp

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

# arreglamos la lentitud del dns en la red NAT de virtualbox-->
# cuando se piden a la vez la direccion ipv4 y la ipv6 de un nombre se pierde una respuesta y cada consulta tarda 5 segundos,
# y wp-cli se corta a los 3, asi que con "single-request-reopen" hacemos que las dos consultas se hagan de una en una
# lo guardamos como hook de dhclient para que se mantenga cuando se renueve la ip, y lo ejecutamos ya
mkdir -p /etc/dhcp/dhclient-exit-hooks.d
cat > /etc/dhcp/dhclient-exit-hooks.d/dns-de-una-en-una <<'EOF'
grep -q 'single-request-reopen' /etc/resolv.conf || echo 'options single-request-reopen' >> /etc/resolv.conf
EOF
source /etc/dhcp/dhclient-exit-hooks.d/dns-de-una-en-una

# actualizamos la lista de paquetes e instalamos los necesarios-->
# nfs-kernel-server (servidor nfs), php-fpm (motor que ejecuta el php) y php-cli (para wp-cli),
# las extensiones de php que pide wordpress (mysql, curl, gd, imagick, intl, mbstring, xml, zip y bcmath),
# mariadb-client (para comprobar la conexion con la bd a traves de haproxy), curl (descargas),
# cron (para las tareas programadas de wordpress) y ufw (firewall)
echo "--> instalando nfs, php-fpm y wp-cli en $(hostname)"
apt-get update
apt-get install -y nfs-kernel-server php-fpm php-cli php-mysql php-curl php-gd php-imagick \
  php-intl php-mbstring php-xml php-zip php-bcmath mariadb-client curl cron ufw

# sacamos la version de php instalada (8.2 en debian 12) para no escribirla a mano en las rutas
PHP_V=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')

# ajustamos las directivas de php en un fichero propio dentro de conf.d para no tocar el php.ini original,
# tanto para php-fpm (la web) como para la linea de comandos (cli, la usa wp-cli)-->
# upload_max_filesize (tamaño maximo de subida) y post_max_size (el tamaño del post tiene que ser igual o mayor al de subida),
# memory_limit (memoria para procesar imagenes grandes), max_execution_time (tiempo para subidas lentas)
# y date.timezone (zona horaria)
for SAPI in fpm cli; do
cat > /etc/php/$PHP_V/$SAPI/conf.d/99-wordpress.ini <<EOF
upload_max_filesize = $SUBIDA
post_max_size = $SUBIDA
memory_limit = 256M
max_execution_time = 300
date.timezone = $WP_ZONA
EOF
done

# php-fpm por defecto escucha en un socket unix (un fichero), que solo sirve dentro de la propia maquina,
# asi que lo cambiamos en su pool (www.conf)-->
# listen (escucha por tcp en su ip de la red interna, puerto 9000)
# y listen.allowed_clients (solo acepta peticiones de los dos servidores web)
# los sed buscan la linea este comentada o no, asi al relanzar el script no se duplica nada
POOL=/etc/php/$PHP_V/fpm/pool.d/www.conf
sed -i -E "s|^;?listen = .*|listen = $IP_NFS:9000|" $POOL
sed -i -E "s|^;?listen\.allowed_clients = .*|listen.allowed_clients = $IP_W1,$IP_W2|" $POOL

# reiniciamos php-fpm para aplicar los cambios
systemctl restart php$PHP_V-fpm

# descargamos wp-cli (herramienta de linea de comandos de wordpress) y lo dejamos como comando "wp"
curl -fsSL -o /usr/local/bin/wp https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar
chmod +x /usr/local/bin/wp

# esperamos a que la bd responda a traves de haproxy (hasta dos minutos y medio), ya que sin ella no se puede instalar wordpress
# MYSQL_PWD es para pasarle la contraseña sin que se vea en la lista de procesos
echo "--> esperando a que la bd responda a traves de haproxy ($IP_PX)"
BD_OK=0
for i in $(seq 1 30); do
    if MYSQL_PWD="$DB_P" mysql -h $IP_PX -u $DB_U -e "SELECT 1" $DB_N >/dev/null 2>&1; then
        BD_OK=1
        break
    fi
    sleep 5
done
if [ "$BD_OK" = "0" ]; then
    echo "ERROR--> no se puede conectar con la bd a traves de haproxy"
    exit 1
fi

# para no repetir las opciones en cada comando-->
# runuser -u www-data (ejecutamos wp-cli como el usuario de php-fpm y no como root, asi el codigo de wordpress
# no se ejecuta con permisos de root y los ficheros que crea ya son suyos),
# WP_CLI_CACHE_DIR (la carpeta personal de www-data es /var/www y no puede escribir en ella, asi que
# la cache de wp-cli la dejamos en tmp) y path (carpeta donde esta wordpress)
WP="runuser -u www-data -- env WP_CLI_CACHE_DIR=/tmp/wp-cli-cache wp --path=$DIR_WP"

# creamos la carpeta de wordpress y se la damos al usuario de php-fpm para que wp-cli pueda descargar wordpress en ella
mkdir -p $DIR_WP
chown www-data:www-data $DIR_WP
# nos movemos a la carpeta de wordpress, ya que www-data no puede entrar en la carpeta desde la que vagrant lanza el script
cd $DIR_WP

# solo descargamos wordpress y creamos el wp-config.php si no estan ya, asi el script se puede volver a lanzar
if [ ! -f $DIR_WP/wp-config.php ]; then

    # descargamos wordpress ya en español
    # cuando sale una version nueva de wordpress, el paquete en español tarda unos dias en publicarse
    # y wp-cli da el error "The requested locale (es_ES) was not found", asi que en ese caso
    # descargamos la version en ingles y el español lo instalamos despues como paquete de idioma
    if ! $WP core download --locale=$WP_IDIOMA --force; then
        echo "AVISO--> no hay paquete de wordpress en $WP_IDIOMA, se descarga en ingles y se instala el idioma despues"
        $WP core download --force
        DESCARGA_INGLES=1
    fi

    # creamos el wp-config.php-->
    # dbname, dbuser y dbpass (datos de la bd), dbhost (la ip de haproxy, nunca la de un nodo),
    # locale (idioma) y dbprefix (prefijo de las tablas, no usamos el de por defecto "wp_" para que sea mas dificil atacar la bd)
    # con extra-php añadimos el codigo para trabajar detras de un balanceador-->
    # si el balanceador nos avisa con la cabecera X-Forwarded-Proto de que el visitante entro por https,
    # se lo decimos a wordpress, si no wordpress pensaria que esta en http y redirigiria sin parar
    $WP config create --dbname="$DB_N" --dbuser="$DB_U" --dbpass="$DB_P" --dbhost=$IP_PX \
      --locale=$WP_IDIOMA --dbprefix=feli_ --force --extra-php <<'PHP'
if ( isset( $_SERVER['HTTP_X_FORWARDED_PROTO'] ) && 'https' === $_SERVER['HTTP_X_FORWARDED_PROTO'] ) {
    $_SERVER['HTTPS'] = 'on';
}
PHP
fi

# estas constantes las ponemos siempre, asi si cambiamos el .env se actualizan al relanzar el script-->
# DB_HOST (la bd siempre a traves de haproxy),
# WP_HOME y WP_SITEURL (la direccion del sitio es la del balanceador, nunca la de un servidor web,
# asi wordpress genera todos sus enlaces con localhost:8080 aunque la peticion le llegue de un servidor web)
# y DISABLE_WP_CRON (wordpress lanza sus tareas programadas llamandose a si mismo, pero desde esta maquina
# no llega a su direccion, que es la del balanceador, asi que las desactivamos y las lanza cron)
$WP config set DB_HOST "$IP_PX"
$WP config set WP_HOME "$WP_URL"
$WP config set WP_SITEURL "$WP_URL"
$WP config set DISABLE_WP_CRON true --raw

# instalamos wordpress sin pasar por el asistente del navegador, solo si no esta ya instalado-->
# url (direccion del sitio, la del balanceador), title (titulo con nuestro nombre),
# admin_* (datos del administrador, que no se llama admin) y skip-email (no intenta mandar el correo de bienvenida)
if ! $WP core is-installed 2>/dev/null; then
    $WP core install --url="$WP_URL" --title="$WP_T" \
      --admin_user="$ADMIN_U" --admin_password="$ADMIN_P" --admin_email="$ADMIN_E" --skip-email
    INSTALACION_NUEVA=1
fi

# idioma, titulo y zona horaria-->
# instalamos y activamos el español para el sitio y el panel (si la traduccion de la ultima version todavia
# no esta publicada avisamos, pero no paramos el despliegue), el titulo con nuestro nombre y la zona horaria de madrid
if ! $WP language core install $WP_IDIOMA --activate; then
    echo "AVISO--> no se ha podido instalar el idioma $WP_IDIOMA, wordpress se queda en ingles"
fi
$WP option update blogname "$WP_T"
$WP option update timezone_string "$WP_ZONA"

# enlaces permanentes con el nombre de la entrada (/%postname%/)
# (en nginx no hace falta .htaccess, lo resuelve el try_files de los servidores web)
$WP rewrite structure '/%postname%/'
$WP rewrite flush

# instalamos y activamos un tema distinto del que trae por defecto
$WP theme install $WP_TEMA --activate

# creamos el contenido solo la primera vez que se instala wordpress, para no duplicarlo al relanzar el script-->
# una pagina y una entrada propias
if [ "${INSTALACION_NUEVA:-0}" = "1" ]; then
    # si wordpress se descargo en ingles, su contenido de ejemplo ("Hello world!", "Sample Page"
    # y "Privacy Policy") esta en ingles, asi que lo borramos y nos quedamos solo con el nuestro
    if [ "${DESCARGA_INGLES:-0}" = "1" ]; then
        for SLUG in hello-world sample-page privacy-policy; do
            ID=$($WP post list --post_type=post,page --post_status=any --name=$SLUG --format=ids)
            if [ -n "$ID" ]; then
                $WP post delete $ID --force
            fi
        done
    fi

    $WP post create --post_type=page --post_status=publish --post_title="Sobre mí" \
      --post_content="Soy Feli, alumno de 2.º de ASIR. Esta web está desplegada con Vagrant en una infraestructura de alta disponibilidad de cuatro capas."

    $WP post create --post_type=post --post_status=publish --post_title="WordPress en alta disponibilidad" \
      --post_content="Esta web funciona sobre ocho máquinas: un balanceador Nginx, dos servidores web Nginx, un servidor NFS con PHP-FPM, un balanceador HAProxy y un clúster MariaDB Galera de tres nodos."
fi

# propietario y permisos-->
# el usuario de php-fpm (www-data) es el propietario, las carpetas con 755, los ficheros con 644
# y el wp-config.php con 640 (tiene la contraseña de la bd, asi el resto de usuarios no puede leerlo)
chown -R www-data:www-data $DIR_WP
find $DIR_WP -type d -exec chmod 755 {} \;
find $DIR_WP -type f -exec chmod 644 {} \;
chmod 640 $DIR_WP/wp-config.php

# como hemos desactivado el cron de wordpress, cron lanza sus tareas programadas cada 5 minutos con wp-cli
# (como www-data, igual que el resto de wp-cli)
cat > /etc/cron.d/wordpress <<EOF
*/5 * * * * www-data WP_CLI_CACHE_DIR=/tmp/wp-cli-cache /usr/local/bin/wp --path=$DIR_WP cron event run --due-now --quiet
EOF

# exportamos la carpeta de wordpress por nfs, en un fichero propio dentro de exports.d, solo a los dos servidores web-->
# ro (solo lectura, los servidores web solo leen los ficheros, quien escribe, por ejemplo al subir una imagen,
# es php-fpm en esta maquina), sync (confirma las escrituras cuando ya estan en el disco),
# no_subtree_check (no comprueba la ruta en cada peticion, es mas rapido y evita errores al renombrar ficheros)
# y root_squash (el root de los servidores web es tratado como un usuario sin permisos)
mkdir -p /etc/exports.d
cat > /etc/exports.d/wordpress.exports <<EOF
$DIR_WP $IP_W1(ro,sync,no_subtree_check,root_squash) $IP_W2(ro,sync,no_subtree_check,root_squash)
EOF

# aplicamos la exportacion y reiniciamos el servidor nfs
systemctl enable nfs-kernel-server
systemctl restart nfs-kernel-server
exportfs -ra
exportfs -v

# configuramos el firewall--> ssh solo desde el host de vagrant,
# y el 2049 (nfs) y el 9000 (php-fpm) solo desde los dos servidores web
ufw --force reset
ufw default deny incoming
ufw allow from $IP_VAGRANT to any port 22 proto tcp
for IP in $IP_W1 $IP_W2; do
    ufw allow from $IP to any port 2049 proto tcp
    ufw allow from $IP to any port 9000 proto tcp
done
ufw --force enable

echo "--> wordpress instalado en $DIR_WP y exportado por nfs a $IP_W1 y $IP_W2"
```

---

# Aprovisionamiento servidores web

---

En nuestro script de aprovisionamiento de los servidores web, el cual estará dentro de la carpeta “scripts”, como bien podemos ver en la ruta que especificamos en el vagrantfile, y que es el mismo para los dos servidores web, empezaremos cargando las variables del archivo “.env”, seguido de actualizar la lista de paquetes y descargar los paquetes necesarios (Nginx, el cliente NFS, curl y ufw), con los paquetes ya descargados montamos la carpeta de WordPress por NFS en la misma ruta que tiene en el servidor NFS, añadiéndola al “fstab” para que se monte sola al arrancar, y hacemos que Nginx no arranque hasta que esté montada, seguimos subiendo el tamaño máximo de subida de Nginx a 64 MB y creando el sitio de WordPress, en el cual cogemos la IP del visitante de la cabecera que nos manda el balanceador, añadimos a cada respuesta una cabecera con el nombre del servidor, hacemos que las redirecciones de Nginx sean relativas para no perder el puerto 8080, y le mandamos los ficheros PHP a PHP-FPM en el servidor NFS por su socket TCP, a continuación activamos nuestro sitio y desactivamos el de por defecto, pasando un test de la configuración y reiniciando Nginx, seguimos configurando el firewall, en el cual solo estaremos permitiendo la conexión por ssh desde nuestra IP de vagrant y el puerto 80 solo desde el balanceador, para acabar comprobando el montaje y que el servidor responde con su cabecera—>

```bash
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
```

---

# Aprovisionamiento balanceador

---

En nuestro script de aprovisionamiento del balanceador, el cual estará dentro de la carpeta “scripts”, como bien podemos ver en la ruta que especificamos en el vagrantfile, empezaremos cargando las variables del archivo “.env”, seguido de actualizar la lista de paquetes y descargar Nginx, curl y ufw, con los paquetes ya descargados creamos un formato de log propio en el que se ve a qué servidor web se ha mandado cada petición, y subimos el tamaño máximo de subida a 64 MB, seguimos creando el sitio del balanceador, con un grupo con los dos servidores web entre los que reparte las peticiones por turnos (apartando durante 10 segundos al que falla 3 veces), y mandándoles las cabeceras con el nombre del sitio con su puerto, la IP del visitante y el protocolo con el que ha entrado, y si un servidor web no responde, la misma petición se la manda al otro, a continuación activamos nuestro sitio y desactivamos el de por defecto, pasando un test de la configuración y reiniciando Nginx, seguimos configurando el firewall, en el cual solo estaremos permitiendo la conexión por ssh desde nuestra IP de vagrant y desde cualquier origen por el puerto 80, para acabar haciendo cuatro peticiones seguidas para comprobar que responden los dos servidores web—>

```bash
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
```

---

# Comprobaciones

---

## Infraestructura

---

Empezamos comprobando el estado de las maquinas—>

![imagen.png](img/imagen%207.png)

Y comprobando por el reenvío de puertos que el balanceador esta expuesto—>

![imagen.png](img/imagen%208.png)

---

## Clúster

---

Una vez hemos accedido por SSH a “serverdatosfeli”, una vez dentro empezamos con una consulta a MariaDB por las variables de Galera de su tamaño y estado del clúster y si tiene todos los datos al día—>

![imagen.png](img/imagen%209.png)

Comprobamos que MariaDB y la replicación de Galera están en escucha—>

![imagen.png](img/imagen%2010.png)

Seguimos con los usuarios de MariaDB y la dirección desde la que pueden acceder—>

![imagen.png](img/imagen%2011.png)

Y por ultimo mostramos el estado del firewall—>

![imagen.png](img/imagen%2012.png)

---

Ahora vamos ha hacer las mismas comprobaciones pero en serverdatos2feli—>

![imagen.png](img/imagen%2013.png)

![imagen.png](img/imagen%2014.png)

![imagen.png](img/imagen%2015.png)

![imagen.png](img/imagen%2016.png)

---

Y por ultimo lo mismo en serverdatos3feli—>

![imagen.png](img/imagen%2017.png)

![imagen.png](img/imagen%2018.png)

![imagen.png](img/imagen%2019.png)

![imagen.png](img/imagen%2020.png)

---

## HAProxy

---

Empezamos como siempre accediendo por ssh, comprobamos que esta en escucha por el puerto 3306—>

![imagen.png](img/imagen%2021.png)

Buscamos mensajes de estado en el log—>

![imagen.png](img/imagen%2022.png)

> Como podemos ver no hay ningún mensaje ni de “UP” ni “DOWN”, ya que como se HAProxy da por bueno los nodos al arrancar, este solo escribe en el log cuando hay un cambio de estado.
> 

Y por ultimo mostramos el firewall—>

![imagen.png](img/imagen%2023.png)

---

## Servidor NFS

---

Al acceder por SSH, empexamos comprobando que carpeta comparte el server NFS con sus opciones—>

![imagen.png](img/imagen%2024.png)

Seguimos con la comprobación de que escucha por un socket TCP en la red interna—>

![imagen.png](img/imagen%2025.png)

Comprobamos en la configuración del pool de PHP-FPM en que dirección escucha y a quien le acepta peticiones—>

![imagen.png](img/imagen%2026.png)

Seguimos con la comprobación de que WordPress se conecta a la base de datos a través de HAProxy y que puede trabajar detrás de un balanceador—>

![imagen.png](img/imagen%2027.png)

A continuación probamos el reparto de conexiones y que esta el acceso directo denegado a un nodo—> 

![imagen.png](img/imagen%2028.png)

Y por ultimo revisamos el cortafuegos—>

![imagen.png](img/imagen%2029.png)

---

## Servidores Web

---

Empezamos accediendo por ssh a serverweb1feli, lo primero que vamos a comprobar es que este servidor tiene montada la carpeta de WordPress desde el server NFS—>

![imagen.png](img/imagen%2030.png)

Seguimos con la comprobación del montaje automático al arrancar en fstab—>

![imagen.png](img/imagen%2031.png)

Comprobamos que no tenemos permisos para escribir en el WordPress—>

![imagen.png](img/imagen%2032.png)

Pasamos a revisar la ip del cliente en el log para fijarnos que no nos da la ip del del balanceador, ya que este nos envía la del cliente—>

![imagen.png](img/imagen%2033.png)

Y por ultimo el cortafuegos—>

![imagen.png](img/imagen%2034.png)

---

Ahora vamos a realizar las mismas comprobaciones en el mismo orden pero en serverweb2feli—>

![imagen.png](img/imagen%2035.png)

---

## Balanceador

---

Empezamos realizando 6 peticiones desde el anfitrión para ver como cambia de server el balanceador—>

![imagen.png](img/imagen%2036.png)

Una vez ya hemos accedido por ssh, comprobamos el log del balanceador con el servidor que ha ido eligiendo—>

![imagen.png](img/imagen%2037.png)

Para acabar con el cortafuegos—>

![imagen.png](img/imagen%2038.png)

---

## WordPress (Navegador)

---

Empezamos accediendo a la pagina principal—>

![imagen.png](img/imagen%2039.png)

Ahora pasamos a acceder al panel de administración—>

![imagen.png](img/imagen%2040.png)

Y por ultimo comprobamos que tema tenemos activo en la pagina—>

![imagen.png](img/imagen%2041.png)

---

# Volver a arrancar el clúster Galera

---

Cuando apagamos todas las máquinas a la vez (`vagrant halt`) y las volvemos a encender (`vagrant up`), el clúster no arranca solo, ya que cada nodo, al encenderse, intenta unirse a los otros dos y no encuentra ningún clúster en marcha al que unirse, y como los aprovisionamientos solo se ejecutan la primera vez, nadie lo vuelve a crear.

 Para arrancarlo de nuevo, primero tenemos que saber qué nodo fue el último en apagarse, ya que es el que tiene los datos más recientes y el único desde el que es seguro volver a crear el clúster. Para ello, entramos en cada nodo y miramos su fichero “grastate.dat”—>

![imagen.png](img/imagen%2042.png)

![imagen.png](img/imagen%2043.png)

![imagen.png](img/imagen%2044.png)

> El nodo que tiene `safe_to_bootstrap: 1` es el que se apagó el último, y es desde el que tenemos que crear el clúster.
> 

Si los nodos se apagaron de golpe (por ejemplo, cerrando VirtualBox), puede que ninguno tenga `safe_to_bootstrap: 1`, en ese caso ejecutamos `sudo galera_recovery` en cada nodo, elegimos el que muestre el número más alto al final de su posición (`...:número`), que es el de la última transacción que tiene, y en ese nodo cambiamos el `safe_to_bootstrap` a 1—>

```bash
sudo sed -i 's/^safe_to_bootstrap: 0/safe_to_bootstrap: 1/' /var/lib/mysql/grastate.dat
```

En el nodo elegido volvemos a crear el clúster—>

![imagen.png](img/imagen%2045.png)

Y en los otros dos nodos, uno detrás de otro, arrancamos MariaDB, que se unen solos al clúster y reciben los cambios que les falten—>

![imagen.png](img/imagen%2046.png)

![imagen.png](img/imagen%2047.png)

Y comprobamos en cualquiera de los nodos que el clúster vuelve a tener tamaño 3 y está en `Primary` y `Synced`—>

![imagen.png](img/imagen%2048.png)

---

# Incidencias

---

**-Se realizo la tarea sin sufrir ninguna incidencia**

---

# Bibliografía

---

- Documentación de Vagrant (redes privadas y red interna de VirtualBox): [https://developer.hashicorp.com/vagrant/docs/providers/virtualbox/networking](https://developer.hashicorp.com/vagrant/docs/providers/virtualbox/networking)
- MariaDB Galera Cluster: [https://mariadb.com/kb/en/galera-cluster/](https://mariadb.com/kb/en/galera-cluster/)
- Arrancar un clúster Galera (galera_new_cluster y safe_to_bootstrap): [https://mariadb.com/kb/en/getting-started-with-mariadb-galera-cluster/](https://mariadb.com/kb/en/getting-started-with-mariadb-galera-cluster/)
- Documentación de HAProxy (`option mysql-check`): [https://docs.haproxy.org/2.6/configuration.html](https://docs.haproxy.org/2.6/configuration.html)
- Documentación de Nginx (balanceo con `upstream` y módulo `real_ip`): [https://nginx.org/en/docs/](https://nginx.org/en/docs/)
- Configuración de los pools de PHP-FPM: [https://www.php.net/manual/es/install.fpm.configuration.php](https://www.php.net/manual/es/install.fpm.configuration.php)
- Servidor NFS en Debian: [https://wiki.debian.org/NFSServerSetup](https://wiki.debian.org/NFSServerSetup)
- Documentación de los comandos de WP-CLI: [https://developer.wordpress.org/cli/commands/](https://developer.wordpress.org/cli/commands/)
- Uso de herramientas de IA: Claude, para el análisis previo de la tarea, con el fin de partir de una buena estructura y de unos fundamentos sólidos que nos permitieran prevenir incidencias durante el despliegue.

---

# Screencast

---

[Ver screencast](screencash.mp4)