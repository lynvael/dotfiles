FROM debian:13.8-slim

EXPOSE 6000 80

RUN apt update && apt -y install certbot && apt autoclean

WORKDIR /certbot
COPY generate-certs.bash .

# запускаем скрипт генерации
ENTRYPOINT ["/bin/bash", "/certbot/generate-certs.bash"]
