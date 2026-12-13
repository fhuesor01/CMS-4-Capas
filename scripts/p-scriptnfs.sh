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
