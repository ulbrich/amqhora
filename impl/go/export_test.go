package amqhora

import "context"

// VacuumInto writes a copy of the container's database to path, as a test
// makes a second copy of a container to merge with.
func (c *Container) VacuumInto(ctx context.Context, path string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	_, err := c.conn.ExecContext(ctx, "VACUUM INTO ?", path)
	return err
}
