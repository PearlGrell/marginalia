module.exports = {
  apps: [{
    name: 'marginalia-relay',
    script: 'relay.js',
    env: { PORT: 3001 },
    restart_delay: 2000,
  }],
};
