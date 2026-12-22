;; Default LILAC OS Generation Registry client configuration (read-only HTTPS pull)
(:version 1
 :registries
 ((:name "herbarium"
   :kind :herbarium
   :url "https://herb.watson.lan"
   :ca-cert "/etc/lilac/watson-lan-caddy-ca.crt"
   :trusted-keys ("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMZhoEQQS56g8OZQqwE/tEzuuFLbK96ieh91fJPZAKU herbarium@herbarium")
   :priority 5
   :enabled t)))
