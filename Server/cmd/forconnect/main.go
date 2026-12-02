package main

import (
	"context"
	"flag"
	"forconnect/server/internal/gateway"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"
)

func main() {
	health := flag.Bool("healthcheck", false, "Check the local gateway")
	backup := flag.String("backup", "", "Write a consistent SQLite backup to a new path")
	pending := flag.Bool("pending-hosts", false, "List verified Host requests awaiting local approval")
	approve := flag.String("approve-host", "", "Approve a full pending Host device ID")
	flag.Parse()
	if *health {
		c := http.Client{Timeout: 3 * time.Second}
		r, err := c.Get("http://127.0.0.1:8080/healthz")
		if err != nil {
			os.Exit(1)
		}
		defer r.Body.Close()
		if r.StatusCode != http.StatusOK {
			os.Exit(1)
		}
		return
	}
	path := os.Getenv("FC_DATABASE")
	if path == "" {
		path = "forconnect.sqlite"
	}
	store, err := gateway.OpenStore(path)
	if err != nil {
		log.Fatal(err)
	}
	defer store.Close()
	if *backup != "" {
		if err = store.Backup(*backup); err != nil {
			log.Fatal(err)
		}
		return
	}
	if *pending {
		if err = store.PrintPendingHosts(os.Stdout); err != nil {
			log.Fatal(err)
		}
		return
	}
	if *approve != "" {
		if err = store.ApproveHost(*approve); err != nil {
			log.Fatal(err)
		}
		log.Print("Host approved")
		return
	}
	addr := os.Getenv("FC_LISTEN")
	if addr == "" {
		addr = "127.0.0.1:8080"
	}
	g := gateway.New(store, os.Getenv("FC_BOOTSTRAP_TOKEN"))
	if err = g.ConfigureVoIP(os.Getenv("FC_VOIP_CERT_FILE"), os.Getenv("FC_VOIP_KEY_FILE"), os.Getenv("FC_APNS_BUNDLE_ID")); err != nil {
		log.Fatal(err)
	}
	value, set := os.LookupEnv("FC_ALLOW_SELF_HOST_REGISTRATION")
	g.AllowHostRequests = true
	g.AllowSelfHostRegistration = gateway.SelfRegistrationAllowed(value, set)
	g.PublicSTUNURLs, err = gateway.ParseSTUNURLs(os.Getenv("FC_STUN_URLS"))
	if err != nil {
		log.Fatal(err)
	}
	s := &http.Server{Addr: addr, Handler: g.Handler(), ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 16 * 1024}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if err = g.StartIM(ctx, filepath.Join(filepath.Dir(path), "im-channel.key")); err != nil {
		log.Print("IM gateway unavailable: ", err)
	}
	go func() {
		<-ctx.Done()
		c, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		s.Shutdown(c)
	}()
	log.Printf("ForConnect gateway protocol=2 listen=%s", addr)
	if err = s.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatal(err)
	}
}
