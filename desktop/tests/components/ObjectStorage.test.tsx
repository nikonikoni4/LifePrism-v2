import { render, fireEvent, screen, waitFor } from '@testing-library/react';
import { expect, it, vi } from 'vitest';
import { ObjectStorage } from '@renderer/spaces/settings/ObjectStorage';
import { settingsCommand } from '@bridge/settings';

const request = vi.hoisted(()=>vi.fn());
vi.mock('@renderer/platform/settingsAdapter',()=>({requestSettings:request}));

it('confirms creation and clears the one-time recovery display',async()=>{
  request.mockResolvedValue({recovery_key:'example-once'});
  render(<ObjectStorage peers={[]} status={undefined} refresh={async()=>undefined}/>);
  fireEvent.click(screen.getByText('新建保险库'));
  expect(request).not.toHaveBeenCalled();
  fireEvent.click(screen.getByText('确认新建保险库'));
  await waitFor(()=>expect(screen.getByText('example-once')).toBeTruthy());
  fireEvent.click(screen.getByText('已安全保存'));
  expect(screen.queryByText('example-once')).toBeNull();
  await waitFor(()=>expect(request).toHaveBeenLastCalledWith({kind:'s3',action:'init',data:{passphrase:'',recovery_key:'example-once'}}));
  expect(settingsCommand.safeParse({kind:'s3',action:'../other',data:{}}).success).toBe(false);
  expect(settingsCommand.safeParse({kind:'s3',action:'sync',data:{admin_seed:'x'}}).success).toBe(false);
});
