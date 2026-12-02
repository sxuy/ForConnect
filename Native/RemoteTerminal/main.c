// Private PTY bridge for an authenticated desktop session. No command logging.
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>
#define LIMIT 16384
static volatile sig_atomic_t stopped, resized;
static void stop_signal(int n) { (void)n; stopped=1; }
static void resize_signal(int n) { (void)n; resized=1; }
static int all(int fd, void *data, size_t n, int writing) {
    unsigned char *p=data;
    while(n && !stopped) {
        ssize_t k=writing?write(fd,p,n):read(fd,p,n);
        if(k<0 && errno==EINTR) continue;
        if(k<=0) return -1;
        p+=k;n-=(size_t)k;
    }
    return n?-1:0;
}
static int send_frame(int fd,unsigned char kind,const void *data,uint32_t n) {
    unsigned char h[5]; uint32_t size=htonl(n);
    h[0]=kind;memcpy(h+1,&size,4);
    return all(fd,h,5,1)||all(fd,(void*)data,n,1)?-1:0;
}
static int read_frame(int fd,unsigned char *kind,unsigned char *data,uint32_t *n) {
    unsigned char h[5];uint32_t size;
    if(all(fd,h,5,0)) return -1;
    memcpy(&size,h+1,4);*n=ntohl(size);*kind=h[0];
    if(*n>LIMIT) return -1;
    return all(fd,data,*n,0);
}
static int window(int fd) {
    struct winsize w={0};char value[64];
    if(ioctl(STDIN_FILENO,TIOCGWINSZ,&w)<0) return 0;
    int n=snprintf(value,sizeof(value),"%u %u",w.ws_col,w.ws_row);
    return send_frame(fd,'R',value,(uint32_t)n);
}
static int client(const char *path) {
    if(!isatty(STDIN_FILENO)) return 2;
    int fd=socket(AF_UNIX,SOCK_STREAM,0);struct sockaddr_un a={0};a.sun_family=AF_UNIX;
    if(fd<0 || strlen(path)>=sizeof(a.sun_path)) return 2;
    strlcpy(a.sun_path,path,sizeof(a.sun_path));
    if(connect(fd,(struct sockaddr*)&a,sizeof(a))) { perror("ForConnection terminal");close(fd);return 2; }
    struct termios original,raw;
    if(tcgetattr(STDIN_FILENO,&original)) {close(fd);return 2;}
    raw=original;cfmakeraw(&raw);
    if(tcsetattr(STDIN_FILENO,TCSADRAIN,&raw)) {close(fd);return 2;}
    signal(SIGWINCH,resize_signal);resized=1;
    unsigned char data[LIMIT+1],kind;uint32_t n;int input_ready=1;
    while(!stopped) {
        if(resized) {resized=0;if(window(fd)) break;}
        struct pollfd p[2]={{fd,POLLIN,0},{STDIN_FILENO,input_ready?POLLIN:0,0}};
        if(poll(p,2,250)<0) {if(errno==EINTR)continue;break;}
        if(p[0].revents&POLLIN) {
            if(read_frame(fd,&kind,data,&n))break;
            if(kind=='D') {if(all(STDOUT_FILENO,data,n,1)||send_frame(fd,'A',NULL,0))break;}
            else if(kind=='K') input_ready=1;
            else if(kind=='X') {if(n)all(STDOUT_FILENO,data,n,1);break;}
            else break;
        } else if(p[0].revents&(POLLHUP|POLLERR|POLLNVAL)) break;
        if(p[1].revents&POLLIN) {
            ssize_t k=read(STDIN_FILENO,data,1024);
            if(k<=0 || send_frame(fd,'I',data,(uint32_t)k))break;
            input_ready=0;
        }
    }
    tcsetattr(STDIN_FILENO,TCSADRAIN,&original);close(fd);
    puts("\n[ForConnection 远程终端已结束]");return 0;
}
static int host(void) {
    struct passwd *user=getpwuid(getuid());
    if(!user || !user->pw_shell || !user->pw_dir)return 2;
    int master;struct winsize size={.ws_row=24,.ws_col=80};
    pid_t child=forkpty(&master,NULL,NULL,&size);
    if(child<0)return 2;
    if(child==0) {
        signal(SIGTERM,SIG_DFL);signal(SIGHUP,SIG_DFL);signal(SIGINT,SIG_DFL);signal(SIGPIPE,SIG_DFL);
        setenv("TERM","xterm-256color",1);setenv("HOME",user->pw_dir,1);setenv("SHELL",user->pw_shell,1);
        chdir(user->pw_dir);execl(user->pw_shell,user->pw_shell,"-l",(char*)NULL);_exit(127);
    }
    unsigned char data[LIMIT+1],kind;uint32_t n;int output_ready=1;
    while(!stopped) {
        struct pollfd p[2]={{STDIN_FILENO,POLLIN,0},{master,output_ready?POLLIN:0,0}};
        if(poll(p,2,250)<0) {if(errno==EINTR)continue;break;}
        if(p[0].revents&POLLIN) {
            if(read_frame(STDIN_FILENO,&kind,data,&n))break;
            if(kind=='I' && n<=1024) {if(all(master,data,n,1)||send_frame(STDOUT_FILENO,'K',NULL,0))break;}
            else if(kind=='A' && n==0) output_ready=1;
            else if(kind=='R' && n<64) {
                data[n]=0;unsigned cols,rows;
                if(sscanf((char*)data,"%u %u",&cols,&rows)!=2 || cols<1 || cols>1000 || rows<1 || rows>1000)break;
                struct winsize w={.ws_row=(unsigned short)rows,.ws_col=(unsigned short)cols};ioctl(master,TIOCSWINSZ,&w);
            } else break;
        } else if(p[0].revents&(POLLHUP|POLLERR|POLLNVAL))break;
        if(p[1].revents&POLLIN) {
            ssize_t k=read(master,data,LIMIT);
            if(k<=0 || send_frame(STDOUT_FILENO,'D',data,(uint32_t)k))break;
            output_ready=0;
        } else if(p[1].revents&(POLLHUP|POLLERR|POLLNVAL))break;
    }
    pid_t fg=tcgetpgrp(master);if(fg>1 && fg!=getpgrp())kill(-fg,SIGHUP);
    kill(-child,SIGHUP);close(master);
    for(int i=0;i<20;i++) {if(waitpid(child,NULL,WNOHANG)==child) {child=-1;break;}usleep(25000);}
    if(child>1) {kill(-child,SIGKILL);waitpid(child,NULL,0);}
    if(!stopped)send_frame(STDOUT_FILENO,'X',NULL,0);
    return 0;
}
int main(int argc,char **argv) {
    if (argc >= 3 && !strcmp(argv[1], "--im-exec")) {
        if (getpgrp() != getpid() && setpgid(0, 0) != 0) return 126;
        execv(argv[2], &argv[2]);
        return 127;
    }
    signal(SIGPIPE,SIG_IGN);signal(SIGTERM,stop_signal);signal(SIGHUP,stop_signal);signal(SIGINT,stop_signal);
    if(argc==2 && !strcmp(argv[1],"--host"))return host();
    if(argc==3 && !strcmp(argv[1],"--connect"))return client(argv[2]);
    fputs("ForConnection private terminal helper\n",stderr);return 2;
}
