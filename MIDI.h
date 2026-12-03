void ve_close(void);
int ve_open(void (*cb)(const char *));
int ve_identity(void);

int ve_endpoint_state(void);
int ve_send_read(const unsigned char *bytes, int length);
