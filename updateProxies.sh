#!/bin/bash

#Script to update proxies and restart instances if proxies are updated in proxies.txt
containers_file="containernames.txt"
proxies_file="proxies.txt"
tun_containers_file="tuncontainers.txt"
updated_proxies_file="updatedproxies.txt"
properties_file="properties.conf"

idlepay_proxies_file="idlepay_proxies.txt"
idlepay_new_proxies_file="idlepay_proxies.new"

# Build the IdlePay proxy-mode list from proxies.txt.
# Same filtering as internetIncome.sh --start: keep http and socks5 proxies
# without the protocol prefix, skip everything else without printing credentials.
build_idlepay_proxies() {
  local output_file=$1
  local line
  local skipped_protocol
  : > "$output_file"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [[ -z "$line" || "$line" == \#* ]] && continue
    if [[ "$line" == http://* || "$line" == socks5://* ]]; then
      echo "${line#*://}" >> "$output_file"
    else
      skipped_protocol="none"
      if [[ "$line" == *://* ]]; then
        skipped_protocol="${line%%://*}"
      fi
      echo "Skipping proxy with unsupported protocol '$skipped_protocol' for IdlePay (only http and socks5 are supported)."
    fi
  done < "$proxies_file"
}

if [ -f $tun_containers_file ]; then
  rm $tun_containers_file
fi

if [ -f $updated_proxies_file ]; then
  rm $updated_proxies_file
fi

if [ ! -f $containers_file ]; then
  echo "$containers_file file does not exist. Exiting.."
  exit 1
fi

if [ ! -f $properties_file ]; then
  echo "$properties_file file does not exist. Exiting.."
  exit 1
fi

if [ ! -f $proxies_file ]; then
  echo "$proxies_file file does not exist. Exiting.."
  exit 1
fi

# Remove special character ^M from properties file
sed -i 's/\r//g' $properties_file

# Read the properties file and export variables to the current shell
while IFS= read -r line; do
  # Ignore lines that start with #
  if [[ $line != '#'* ]]; then
      # Split the line at the first occurrence of =
      key="${line%%=*}"
      value="${line#*=}"
      # Trim leading and trailing whitespace from key and value
      key="${key%"${key##*[![:space:]]}"}"
      value="${value%"${value##*[![:space:]]}"}"
      # Ignore lines without a value after =
      if [[ -n $value ]]; then
          # Replace variables with their values
          value=$(eval "echo $value")
          # Export the key-value pairs as variables
          export "$key"="$value"
      fi
  fi
done < $properties_file

# Remove special characters ^M from proxies file
sed -i 's/\r//g' $proxies_file

# IdlePay proxy mode: one container reads all proxies from idlepay_proxies.txt
idlepay_proxy_container=""
if [[ $IDLEPAY_KEY && "$IDLEPAY_PROXY_MODE" = true ]]; then
  for container in `cat $containers_file | grep ^idlepay`
  do
    if sudo docker inspect $container >/dev/null 2>&1; then
      container_mounts=" `sudo docker inspect --format='{{range .Mounts}}{{.Destination}} {{end}}' $container` "
      if [[ "$container_mounts" == *" /proxies.txt "* ]]; then
        idlepay_proxy_container=$container
      fi
    fi
  done
fi

# ProxyBase proxy mode: one container reads proxies.txt directly
proxybase_proxy_container=""
if [[ $PROXYBASE_ACCOUNT_ID && "$PROXYBASE_PROXY_MODE" = true ]]; then
  for container in `cat $containers_file | grep ^proxybase`
  do
    if sudo docker inspect $container >/dev/null 2>&1; then
      container_mounts=" `sudo docker inspect --format='{{range .Mounts}}{{.Destination}} {{end}}' $container` "
      if [[ "$container_mounts" == *" /app/proxies.txt "* ]]; then
        proxybase_proxy_container=$container
      fi
    fi
  done
fi

if [[ $idlepay_proxy_container ]]; then
  # Never leave the temporary list behind, whichever way the script exits
  trap 'rm -f "$idlepay_new_proxies_file"' EXIT
  # Build the new list first and keep the current one if no proxy is usable
  build_idlepay_proxies "$idlepay_new_proxies_file"
  if [ ! -s "$idlepay_new_proxies_file" ]; then
    rm -f "$idlepay_new_proxies_file"
    echo "No http or socks5 proxies found in $proxies_file for IdlePay. Exiting.."
    exit 1
  fi
fi

# Without tun containers, only proxy-mode apps run: update their proxies and restart only their containers
if [[ $idlepay_proxy_container || $proxybase_proxy_container ]] && ! grep -q '^tun' $containers_file; then
  if [[ $idlepay_proxy_container ]]; then
    echo "Updating IdlePay proxies"
    # Overwrite in place so the file mounted into the container keeps the same inode
    cat "$idlepay_new_proxies_file" > "$idlepay_proxies_file"
    rm -f "$idlepay_new_proxies_file"
    echo "Restarting IdlePay container"
    sudo docker restart $idlepay_proxy_container
  fi
  if [[ $proxybase_proxy_container ]]; then
    # ProxyBase reads proxies.txt directly, so a restart loads the new list
    echo "Restarting ProxyBase container"
    sudo docker restart $proxybase_proxy_container
  fi
  exit 0
fi

# Get tun containers and stop other containers
for container in `cat $containers_file`
do
if sudo docker inspect $container >/dev/null 2>&1; then
  container_image=`sudo docker inspect --format='{{.Config.Image}}' $container`
  if [[ $container_image == "xjasonlyu/tun2socks"* ]]; then
    echo $container | tee -a $tun_containers_file
  fi
fi
done

# Store formatted proxies in a new file
while IFS= read -r line || [ -n "$line" ]; do
      if [[ "$line" =~ ^[^#].* ]]; then
        i=`expr $i + 1`
       echo $line | tee -a $updated_proxies_file
      fi
done < $proxies_file

if [ ! -f $tun_containers_file ]; then
  echo "$tun_containers_file file does not exist. Exiting.."
  exit 1
fi

if [ ! -f $updated_proxies_file ]; then
  echo "$updated_proxies_file file does not exist. Exiting.."
  exit 1
fi

# Match the number of containers with proxies
if [ `cat $tun_containers_file|wc -l` == `cat $updated_proxies_file|wc -l` ]; then
echo "Updating Proxies"
while read container_id <&3 && read container_proxy <&4; do
  container_image=`sudo docker inspect --format='{{.Config.Image}}' $container_id`
  if [[ $container_image == "xjasonlyu/tun2socks"* ]]; then
    sudo docker exec $container_id sh -c "sed -i \"\#--proxy#s#.*#    --proxy ${container_proxy//\//\\\\/} \\\\\#\" entrypoint.sh"
  fi
done 3<$tun_containers_file 4<$updated_proxies_file
else
  echo "Number of containers do not match proxies. Exiting.."
  exit 1
fi

# IdlePay proxy mode alongside tun containers: update its list before every container is restarted below
if [[ $idlepay_proxy_container ]]; then
  echo "Updating IdlePay proxies"
  # Overwrite in place so the file mounted into the container keeps the same inode
  cat "$idlepay_new_proxies_file" > "$idlepay_proxies_file"
  rm -f "$idlepay_new_proxies_file"
fi

# Stop all containers
for container in `cat $containers_file`
do
if sudo docker inspect $container >/dev/null 2>&1; then
  sudo docker stop $container
fi
done

echo "Waiting for 5 seconds before starting"
sleep 5

# Restart/Start all containers
echo "Restarting Containers"
for container in `cat $containers_file`
do
  sudo docker restart $container
done
