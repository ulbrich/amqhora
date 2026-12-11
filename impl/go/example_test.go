package amqhora_test

import (
	"context"
	"errors"
	"fmt"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

func Example() {
	ctx := context.Background()
	c, err := amqhora.Create(ctx, amqhora.Memory) // or a path such as "notes.amqhora"
	if err != nil {
		panic(err)
	}
	defer c.Close()

	docs, _ := c.CreateFolder(ctx, amqhora.RootID, "Docs")
	readme, _ := c.CreateFile(ctx, docs, "readme.md")
	_ = c.SetDeletable(ctx, readme, false) // protect it

	err = c.Trash().Delete(ctx, docs)
	fmt.Println(errors.Is(err, amqhora.ErrNotDeletable), err)

	path, _ := c.PathOf(ctx, readme)
	fmt.Println(path)
	// Output:
	// true amqhora: NOT_DELETABLE: the node or something inside it is not deletable
	// Docs/readme.md
}
