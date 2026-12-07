package config

import (
	"io"
	"testing"
)

func TestCustomConferenceURLPreserved(t *testing.T) {
	const link = "https://meet.example/join/a?token=x,y#room"
	c, err := ParseClientJSON([]byte(`{"provider":"custom","peer":"127.0.0.1:53530","vk":{"links":["`+link+`"]}}`), "")
	if err != nil {
		t.Fatal(err)
	}
	if len(c.VK.Links) != 1 || c.VK.Links[0] != link {
		t.Fatal("conference URL was normalized as a VK invite")
	}
	cli, err := ParseClient([]string{"-provider", "custom", "-peer", "127.0.0.1:53530", "-link", link}, io.Discard)
	if err != nil || cli.VK.Links[0] != link {
		t.Fatalf("CLI URL changed: %v", err)
	}
	if _, err = ParseClientJSON([]byte(`{"provider":"custom","peer":"127.0.0.1:53530","vk":{"links":["http://meet.example"]}}`), ""); err == nil {
		t.Fatal("accepted insecure page")
	}
}
