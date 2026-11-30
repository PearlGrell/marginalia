# Oracle VM deploy

## One-time setup

```bash
# 1. Install Node.js + PM2
curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -
sudo apt install -y nodejs
sudo npm install -g pm2

# 2. Install Tailscale
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up
# Note your machine name, e.g. oracle-vm.tail1234.ts.net

# 3. Enable Tailscale Funnel (makes it public HTTPS)
sudo tailscale funnel 3001

# 4. Open port 3001 in Oracle Cloud security list (if needed)
# OCI Console → VCN → Security List → Ingress Rules → add TCP 3001

# 5. Deploy
cd /opt
sudo git clone <this-repo> marginalia
cd marginalia/server
npm install
pm2 start ecosystem.config.js
pm2 save
pm2 startup   # follow the printed command to auto-start on reboot
```

## Build the Flutter app with the relay host

```powershell
flutter build apk --dart-define=RELAY_HOST=140.238.251.152
```

Replace `oracle-vm.tail1234.ts.net` with your actual Tailscale hostname.

## Update

```bash
cd /opt/marginalia && git pull && pm2 restart marginalia-relay
```
