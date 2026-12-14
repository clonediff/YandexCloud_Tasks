#!/usr/bin/bash

RED=$'\e[31m'
GREEN=$'\e[32m'
ORANGE=$'\e[33m'
CYAN=$'\e[96m'
RESET=$'\e[0m'
BLINK=$'\e[5m'

error_msg() {
    echo "${RED}error:${RESET} $1" >&2 
    if ${2:-false}; then
        echo "Usage: manage-jmix-bookstore.sh <mode>" >&2
        echo "Modes:" >&2
        echo -e "\tcreate\tCreates necessary resources" >&2
        echo -e "\tdelete\tDeletes resources" >&2
    fi
    exit 1
}

docker_compose_content="
services:
  postgres:
    image: postgres:15
    container_name: postgres
    environment:
      POSTGRES_DB: bookstore
      POSTGRES_USER: root
      POSTGRES_PASSWORD: root
    restart: always
    volumes:
      - bookstore-postgres-data:/var/lib/postgresql/data
  
  bookstore:
    image: jmix/jmix-bookstore
    container_name: bookstore
    environment:
      MAIN_DATASOURCE_URL: jdbc:postgresql://postgres/bookstore
    ports:
      - "8080:8080"
    depends_on:
      - postgres
    restart: always

volumes:
  bookstore-postgres-data:

"

if [[ $# != 1 ]]; then error_msg "Mode must be passed and nothing else" true; fi


RESOURCE_PREFIX="ipiris01"
ZONE="ru-central1-d"

NETWORK_NAME="${RESOURCE_PREFIX}-network"
SUBNET_NAME="${RESOURCE_PREFIX}-subnet"

DISK_NAME="${RESOURCE_PREFIX}-docker-engine-boot-disk"
VM_NAME="${RESOURCE_PREFIX}-docker-engine"

SSH_KEY="${HOME}/.ssh/${RESOURCE_PREFIX}-docker-engine"
SSH_KEY_PUB="${SSH_KEY}.pub"

if [[ ! -f "${SSH_KEY}" || ! -f "${SSH_KEY_PUB}" ]]; then
    error_msg "Private and public SSH-keys must be exist by path: '${SSH_KEY}' and '${SSH_KEY_PUB}'"
fi


case "$1" in
    create)
        echo "Checking network..."
        if network_id=$(yc vpc network get ${NETWORK_NAME} \
            --format json \
            --jq ".id" \
            2>/dev/null)
        then
            echo "Network ${NETWORK_NAME} already exists, ID: ${network_id}";
        else
            echo "Creating network ${NETWORK_NAME}..."
            network_id=$(yc vpc network create \
                --name ${NETWORK_NAME} \
                --format json \
                --jq ".id")
            echo "Network ${NETWORK_NAME} created with ID: ${network_id}"
        fi

        echo "Checking subnet..."
        if subnet_id=$(yc vpc subnet get ${SUBNET_NAME} \
            --format json \
            --jq "{id, network_id}" \
            2>/dev/null)
        then
            subnet_network_id=$(jq -r ".network_id" <<< "${subnet_id}")
            subnet_id=$(jq -r ".id" <<< "${subnet_id}")

            if [[ $subnet_network_id != $network_id ]]; then
                error_msg "Subnet ${SUBNET_NAME} already exists, ID: ${subnet_id}. But network is different, ID: ${subnet_network_id}" false;
            fi

            echo "Subnet ${SUBNET_NAME} already exists, ID: ${subnet_id}";
        else
            echo "Creating subnet ${SUBNET_NAME}..."
            subnet_id=$(yc vpc subnet create \
                --name "${SUBNET_NAME}" \
                --zone "${ZONE}" \
                --network-id "${network_id}" \
                --range "192.168.10.0/24" \
                --format json \
                --jq '.id')
            echo "Subnet ${SUBNET_NAME} created with ID: ${subnet_id}"
        fi

        echo "Checking virtual machine..."
        if vm_info=$(yc compute instance get ${VM_NAME} \
            --format json \
            2>/dev/null)
        then
            echo "Virtual machine ${VM_NAME} already exists, ID: $(jq -r ".id" <<< "${vm_info}")";
        else
            echo "Creating virtual machine ${VM_NAME}..."
            if disk_id=$(yc compute disk get ${DISK_NAME} \
                --format json \
                --jq ".id" \
                2>/dev/null)
            then
                error_msg "Disk ${DISK_NAME} already exists, ID: ${disk_id}" false;
            fi

            tmp_docker_file=$(mktemp)
            echo "$docker_compose_content" > "$tmp_docker_file"
            trap 'rm -f "$tmp_docker_file"' EXIT

            vm_info=$(yc compute instance create-with-container \
                --name ${VM_NAME} \
                --hostname ${VM_NAME} \
                --zone "${ZONE}" \
                --platform "standard-v3" \
                --memory 8 \
                --cores 2 \
                --core-fraction 20 \
                --create-boot-disk "name=${DISK_NAME},type=network-ssd,size=25,auto-delete=yes" \
                --preemptible=true \
                --network-interface "subnet-id=${subnet_id},nat-ip-version=ipv4,ipv4-address=auto" \
                --ssh-key "${SSH_KEY_PUB}" \
                --docker-compose-file "$tmp_docker_file" \
                --format json)
            rm -f "$tmp_docker_file"

            echo "Virtual machine ${VM_NAME} created with ID: $(jq -r ".id" <<< "${vm_info}")"
        fi

        public_ip=$(jq -r ".network_interfaces[0].primary_v4_address.one_to_one_nat.address" <<< "${vm_info}")

        echo "${GREEN}Environment is created${RESET}"
        echo "ssh -i ${SSH_KEY} yc-user@${public_ip}"
        echo "http://${public_ip}:8080"

    ;;
    delete)
        echo "Checking virtual machine..."
        if vm_id=$(yc compute instance get ${VM_NAME} \
            --format json \
            --jq ".id" \
            2>/dev/null)
        then
            echo "Deleting virtual machine ${VM_NAME}, ID: ${vm_id}..."
            yc compute instance delete --id ${vm_id}
            echo "Virtual machine ${VM_NAME} deleted"
        else
            echo "Virtual machine ${VM_NAME} does not exist. Skipping..."
        fi

        echo "Checking disk..." # ipiris00-docker-engine-boot-disk
        if disk_id=$(yc compute disk get ${DISK_NAME} \
            --format json \
            --jq ".id" \
            2>/dev/null)
        then
            echo "Deleting disk ${DISK_NAME}, ID: ${disk_id}..."
            yc compute disk delete --id ${disk_id}
            echo "Disk ${DISK_NAME} deleted"
        else
            echo "Disk ${DISK_NAME} does not exist. Skipping..."
        fi

        echo "Checking subnet..." # ipiris00-subnet
        if subnet_id=$(yc vpc subnet get ${SUBNET_NAME} \
            --format json \
            --jq ".id" \
            2>/dev/null)
        then
            echo "Deleting subnet ${SUBNET_NAME}, ID: ${subnet_id}..."
            yc vpc subnet delete --id ${subnet_id}
            echo "Subnet ${SUBNET_NAME} deleted"
        else
            echo "Subnet ${SUBNET_NAME} does not exist. Skipping..."
        fi

        echo "Checking network..." # ipiris00-network
        if network_id=$(yc vpc network get ${NETWORK_NAME} \
            --format json \
            --jq ".id" \
            2>/dev/null)
        then
            echo "Deleting network ${NETWORK_NAME}, ID: ${network_id}..."
            yc vpc network delete --id ${network_id}
            echo "Network ${NETWORK_NAME} deleted"
        else
            echo "Network ${NETWORK_NAME} does not exist. Skipping..."
        fi

        echo "${GREEN}All resources deleted${RESET}"
    ;;
    *) error_msg "Passed unknown mode: '$1'" true;;
esac
