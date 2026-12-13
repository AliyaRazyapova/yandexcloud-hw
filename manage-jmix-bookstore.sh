#!/bin/bash

PREFIX="ipiris10"
NETWORK_NAME="${PREFIX}-network"
SUBNET_NAME="${PREFIX}-subnet"
VM_NAME="${PREFIX}-docker-engine"
DISK_NAME="${PREFIX}-docker-engine-boot-disk"
ZONE="ru-central1-d"
SUBNET_CIDR="192.168.10.0/24"
SSH_KEY_PATH="$HOME/.ssh/${PREFIX}-docker-engine"
SSH_PUB_KEY_PATH="${SSH_KEY_PATH}.pub"

check_exists() {
    yc "$1" "$2" list 2>/dev/null | grep -q "$3"
}

show_help() {
    echo "Использование: $0 {create|delete}"
    echo "  create - создание ресурсов"
    echo "  delete - удаление ресурсов"
}

if [ "$#" -ne 1 ]; then
    show_help
    exit 1
fi

MODE=$1

if [ "$MODE" != "create" ] && [ "$MODE" != "delete" ]; then
    echo "Ошибка: Неверный аргумент '$MODE'."
    show_help
    exit 1
fi

if [ "$MODE" == "create" ]; then
    echo "=== Режим: Создание ресурсов ==="

    if [ ! -f "$SSH_KEY_PATH" ]; then
        echo "Ошибка: Закрытый ключ не найден: $SSH_KEY_PATH"
        exit 1
    fi
    if [ ! -f "$SSH_PUB_KEY_PATH" ]; then
        echo "Ошибка: Открытый ключ не найден: $SSH_PUB_KEY_PATH"
        exit 1
    fi
    echo "SSH ключи найдены."

    if check_exists "vpc" "network" "$NETWORK_NAME"; then
        echo "Сеть '$NETWORK_NAME' уже существует. Пропуск."
    else
        echo "Создание сети '$NETWORK_NAME'..."
        yc vpc network create --name "$NETWORK_NAME" || { echo "Ошибка создания сети"; exit 1; }
        echo "Сеть создана."
    fi

    if check_exists "vpc" "subnet" "$SUBNET_NAME"; then
        echo "Подсеть '$SUBNET_NAME' уже существует. Пропуск."
    else
        echo "Создание подсети '$SUBNET_NAME'..."
        NET_ID=$(yc vpc network get --name "$NETWORK_NAME" --format json | python3 -c "import sys, json; print(json.load(sys.stdin)['id'])")
        yc vpc subnet create --name "$SUBNET_NAME" --zone "$ZONE" --range "$SUBNET_CIDR" --network-id "$NET_ID" || { echo "Ошибка создания подсети"; exit 1; }
        echo "Подсеть создана."
    fi

    if check_exists "compute" "instance" "$VM_NAME"; then
        echo "ВМ '$VM_NAME' уже существует. Пропуск."
    else
        echo "Создание ВМ '$VM_NAME'..."
        yc compute instance create \
            --name "$VM_NAME" \
            --hostname "$VM_NAME" \
            --zone "$ZONE" \
            --platform standard-v3 \
            --cores 2 \
            --core-fraction 20 \
            --memory 8GB \
            --preemptible \
            --create-boot-disk name="$DISK_NAME",size=25,type=network-ssd,image-family=container-optimized-image,image-folder-id=standard-images \
            --network-interface subnet-name="$SUBNET_NAME",nat-ip-version=ipv4 \
            --ssh-key "$SSH_PUB_KEY_PATH" || { echo "Ошибка создания ВМ"; exit 1; }

        echo "ВМ создана."

        echo "Ожидание готовности ВМ (3 минуты)..."
        sleep 180

        PUBLIC_IP=$(yc compute instance get "$VM_NAME" --format json | python3 -c "import sys, json; print(json.load(sys.stdin)['network_interfaces'][0]['primary_v4_address']['one_to_one_nat']['address'])" 2>/dev/null)

        echo "Настройка Docker и запуск контейнеров через SSH..."
        ssh -o StrictHostKeyChecking=no -i "$SSH_KEY_PATH" yc-user@"$PUBLIC_IP" bash -s << 'SSH_EOF'
sudo usermod -aG docker yc-user 2>/dev/null || true
sudo systemctl enable docker
sudo systemctl start docker
sudo tee /etc/docker-compose.yaml > /dev/null << 'COMPOSE_EOF'
services:
  db:
    image: postgres:15
    environment:
      POSTGRES_USER: root
      POSTGRES_PASSWORD: root
      POSTGRES_DB: bookstore
    restart: always
  app:
    image: jmix/jmix-bookstore
    environment:
      MAIN_DATASOURCE_URL: jdbc:postgresql://db/bookstore
    ports:
      - "8080:8080"
    depends_on:
      - db
    restart: always
COMPOSE_EOF
cd /etc && sudo docker compose down 2>/dev/null || true
cd /etc && sudo docker compose up -d
SSH_EOF

        echo "Ожидание запуска контейнеров (30 секунд)..."
        sleep 30
    fi

    PUBLIC_IP=$(yc compute instance get "$VM_NAME" --format json | python3 -c "import sys, json; print(json.load(sys.stdin)['network_interfaces'][0]['primary_v4_address']['one_to_one_nat']['address'])" 2>/dev/null)

    echo "========================================="
    echo "Ресурсы успешно созданы!"
    echo "SSH подключение: ssh -i $SSH_KEY_PATH yc-user@$PUBLIC_IP"
    echo "Веб-приложение: http://$PUBLIC_IP:8080"
    echo "========================================="

elif [ "$MODE" == "delete" ]; then
    echo "=== Режим: Удаление ресурсов ==="

    if check_exists "compute" "instance" "$VM_NAME"; then
        echo "Удаление ВМ '$VM_NAME'..."
        yc compute instance delete --name "$VM_NAME" || { echo "Ошибка удаления ВМ"; exit 1; }
        echo "ВМ удалена."
    else
        echo "ВМ '$VM_NAME' не найдена. Пропуск."
    fi

    if check_exists "compute" "disk" "$DISK_NAME"; then
        echo "Удаление диска '$DISK_NAME'..."
        yc compute disk delete --name "$DISK_NAME" || { echo "Ошибка удаления диска"; exit 1; }
        echo "Диск удален."
    else
        echo "Диск '$DISK_NAME' не найден (удален вместе с ВМ). Пропуск."
    fi

    if check_exists "vpc" "subnet" "$SUBNET_NAME"; then
        echo "Удаление подсети '$SUBNET_NAME'..."
        yc vpc subnet delete --name "$SUBNET_NAME" || { echo "Ошибка удаления подсети"; exit 1; }
        echo "Подсеть удалена."
    else
        echo "Подсеть '$SUBNET_NAME' не найдена. Пропуск."
    fi

    if check_exists "vpc" "network" "$NETWORK_NAME"; then
        echo "Удаление сети '$NETWORK_NAME'..."
        yc vpc network delete --name "$NETWORK_NAME" || { echo "Ошибка удаления сети"; exit 1; }
        echo "Сеть удалена."
    else
        echo "Сеть '$NETWORK_NAME' не найдена. Пропуск."
    fi

    echo "========================================="
    echo "Процесс удаления завершен."
    echo "========================================="
fi

exit 0
