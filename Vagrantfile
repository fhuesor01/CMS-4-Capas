# -*- mode: ruby -*-
# vi: set ft=ruby :

# --- nombres de las maquinas (hostname y nombre en virtualbox)
N_LB  = "balanceadorfeli"
N_W1  = "serverweb1feli"
N_W2  = "serverweb2feli"
N_NFS = "serverNFSfeli"
N_PX  = "proxyBBDDfeli"
N_D1  = "serverdatosfeli"
N_D2  = "serverdatos2feli"
N_D3  = "serverdatos3feli"

# --- red interna
# nombre de la red interna de virtualbox (intnet), la maquina anfitriona no tiene interfaz en esta
RED_INT = "redfeli"
# direccionamiento de la red interna
RED    = "192.168.20.0/24"
IP_LB  = "192.168.20.10"
IP_W1  = "192.168.20.11"
IP_W2  = "192.168.20.12"
IP_NFS = "192.168.20.20"
IP_PX  = "192.168.20.30"
IP_D1  = "192.168.20.41"
IP_D2  = "192.168.20.42"
IP_D3  = "192.168.20.43"

# --- puerto
# puerto del anfitrion que redirigimos al 80 del balanceador, es el unico puerto reenviado de toda la infraestructura
# (si se cambia, hay que cambiar tambien WP_URL en scripts/.env)
P_HTTP = 8080

# --- memoria (MB)
# 512 para cada maquina y 1024 para cada nodo del cluster
RAM     = 512
RAM_BD  = 1024

# las ips se las pasamos a todos los scripts como variables de entorno, asi solo estan escritas aqui
# (el resto de variables, bd, usuarios, contraseñas... estan en scripts/.env)
IPS = {
  "RED" => RED, "IP_LB" => IP_LB, "IP_W1" => IP_W1, "IP_W2" => IP_W2, "IP_NFS" => IP_NFS,
  "IP_PX" => IP_PX, "IP_D1" => IP_D1, "IP_D2" => IP_D2, "IP_D3" => IP_D3
}

Vagrant.configure("2") do |config|

  # box oficial de Debian 12 (Bookworm), la misma para las 8 maquinas
  config.vm.box = "debian/bookworm64"

  # las maquinas se crean en el orden en que estan escritas-->
  # 1- cluster galera (capa 4), 2- haproxy (capa 3), 3- nfs + php-fpm (capa 2),
  # 4- servidores web (capa 2) y 5- balanceador (capa 1)
  # asi cada maquina dispone de lo que necesita cuando se aprovisiona


  # --- CAPA 4--> cluster mariadb galera de tres nodos
  # los tres nodos usan el mismo script, solo cambia es su nombre, numero de nodo y su ip
  [[N_D1, IP_D1, "1"], [N_D2, IP_D2, "2"], [N_D3, IP_D3, "3"]].each do |nombre, ip, nodo|
    config.vm.define nombre do |bd|
      # con esta linea estamos identificando el nombre de la maquina
      bd.vm.hostname = nombre
      # ip fija en la red interna
      bd.vm.network "private_network", ip: ip, virtualbox__intnet: RED_INT

      # aqui estamos especificando a Vbox, las caracteristicas de la maquina-->
      # nombre, RAM y CPUs
      bd.vm.provider "virtualbox" do |vb|
        vb.name   = nombre
        vb.memory = RAM_BD
        vb.cpus   = 1
      end

      bd.vm.provision "shell", name: "galera", path: "scripts/p-scriptgalera.sh",
        env: IPS.merge("NODO" => nodo, "IP_NODO" => ip)
    end
  end


  # --- CAPA 3--> balanceador de base de datos haproxy
  config.vm.define N_PX do |px|
    px.vm.hostname = N_PX
    px.vm.network "private_network", ip: IP_PX, virtualbox__intnet: RED_INT

    px.vm.provider "virtualbox" do |vb|
      vb.name   = N_PX
      vb.memory = RAM
      vb.cpus   = 1
    end

    px.vm.provision "shell", name: "haproxy", path: "scripts/p-scripthaproxy.sh", env: IPS
  end


  # --- CAPA 2--> servidor nfs con php-fpm y wordpress
  config.vm.define N_NFS do |nfs|
    nfs.vm.hostname = N_NFS
    nfs.vm.network "private_network", ip: IP_NFS, virtualbox__intnet: RED_INT

    nfs.vm.provider "virtualbox" do |vb|
      vb.name   = N_NFS
      vb.memory = RAM
      vb.cpus   = 1
    end

    nfs.vm.provision "shell", name: "nfs", path: "scripts/p-scriptnfs.sh", env: IPS
  end


  # --- CAPA 2--> servidores web nginx
  # los dos usan el mismo script
  [[N_W1, IP_W1], [N_W2, IP_W2]].each do |nombre, ip|
    config.vm.define nombre do |web|
      web.vm.hostname = nombre
      web.vm.network "private_network", ip: ip, virtualbox__intnet: RED_INT

      web.vm.provider "virtualbox" do |vb|
        vb.name   = nombre
        vb.memory = RAM
        vb.cpus   = 1
      end

      web.vm.provision "shell", name: "web", path: "scripts/p-scriptweb.sh", env: IPS
    end
  end


  # --- CAPA 1--> balanceador de carga nginx
  config.vm.define N_LB do |lb|
    lb.vm.hostname = N_LB
    lb.vm.network "private_network", ip: IP_LB, virtualbox__intnet: RED_INT

    # reenvio del 8080 de nuestro host al 80 del balanceador (la unica maquina expuesta)
    lb.vm.network "forwarded_port", guest: 80, host: P_HTTP

    lb.vm.provider "virtualbox" do |vb|
      vb.name   = N_LB
      vb.memory = RAM
      vb.cpus   = 1
    end

    lb.vm.provision "shell", name: "balanceador", path: "scripts/p-scriptbalanceador.sh", env: IPS
  end
end
